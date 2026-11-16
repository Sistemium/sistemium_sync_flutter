import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart' show kIsWeb, kDebugMode, compute;
import 'package:flutter/material.dart' hide Row;
import 'package:http/http.dart' as http;
import 'package:objectid/objectid.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sistemium_sync_flutter/shadow_tables.dart';
import 'package:sistemium_sync_flutter/sent_rows.dart';
import 'package:sistemium_sync_flutter/sync_abstract.dart';
import 'package:sistemium_sync_flutter/sync_logger.dart';
import 'package:sqlite3/common.dart';
import 'package:sqlite_async/sqlite_async.dart';

const int _fetchPageSize = 10000;

// Queue item for sync operations
class SyncQueueItem {
  final String method;
  final Map<String, dynamic> arguments;

  SyncQueueItem({required this.method, this.arguments = const {}});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncQueueItem &&
          runtimeType == other.runtimeType &&
          method == other.method &&
          const DeepCollectionEquality().equals(arguments, other.arguments);

  @override
  int get hashCode =>
      method.hashCode ^ const DeepCollectionEquality().hash(arguments);
}

class BackendNotifier extends ChangeNotifier {
  final AbstractPregeneratedMigrations abstractPregeneratedMigrations;
  final AbstractSyncConstants abstractSyncConstants;
  final AbstractMetaEntity abstractMetaEntity;

  SqliteDatabase? _db;
  bool _sseConnected = false;
  StreamSubscription? _eventSubscription;
  http.Client? _sseClient;
  String? _serverUrl;
  String? userId;
  String? _authToken;

  final Map<String, Timer?> _retryTimers = {};

  // Sync queue system
  final List<SyncQueueItem> _syncQueue = [];
  final ValueNotifier<bool> isProcessingQueue = ValueNotifier<bool>(false);

  // A table's send and fetch run one at a time. An app can pull a table at any
  // moment, also during the full sync, and two at once would post the same
  // unsynced rows twice.
  final Map<String, Future<void>> _tableSyncs = {};

  BackendNotifier({
    required this.abstractPregeneratedMigrations,
    required this.abstractSyncConstants,
    required this.abstractMetaEntity,
  });

  // DEPRECATED: Direct database access is now forbidden
  // Use wrapper methods: getAll(), watch(), execute() instead
  @Deprecated('Use wrapper methods instead of direct db access')
  SqliteDatabase? get db => _db;

  /// Check if database has been initialized
  /// Use this instead of `backend.db != null`
  bool get isInitialized => _db != null;

  // Single helper for JSON parsing in isolate
  static Map<String, dynamic> _parseJsonInIsolate(String body) {
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<void> initDb({
    required String serverUrl,
    required String userId,
    String? authToken,
  }) async {
    _serverUrl = serverUrl;
    this.userId = userId;
    _authToken = authToken;
    final tempDb = await _openDatabase();
    await abstractPregeneratedMigrations.migrations.migrate(tempDb);

    // Ensure system tables are registered in syncing_table before exposing DB
    await _ensureTableRegistration(tempDb, 'RulesBoard');
    await _ensureTableRegistration(tempDb, 'Archive');

    _db = tempDb;
    _startSyncer();
    notifyListeners();
  }

  Future<void> deinitDb() async {
    await _stopSyncing();
    if (_db != null) await _db!.close();
    _db = null;
    notifyListeners();
  }

  /// Stops the server side of the sync: the SSE stream and the retry timers.
  Future<void> _stopSyncing() async {
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    _sseClient?.close();
    _sseClient = null;
    _sseConnected = false;

    // Cancel all retry timers
    for (var timer in _retryTimers.values) {
      timer?.cancel();
    }
    _retryTimers.clear();
  }

  /// Empties the local database and rebuilds its schema in place, so the
  /// next sync starts from nothing: every table goes (the migration table
  /// with them, which is what makes [AbstractPregeneratedMigrations] create
  /// the schema afresh), the system tables are registered again and the
  /// syncer restarts with empty cursors.
  ///
  /// This is the only way to start over while the app runs. Deleting the
  /// database files does not work: the connection pool is shared per path for
  /// the whole process and survives [deinitDb], so a new database opened on
  /// the same path re-attaches to the old, already unlinked file and keeps
  /// serving its data until the next launch.
  Future<void> resetDb() async {
    final db = _db;
    if (db == null) {
      throw StateError('resetDb called before initDb');
    }
    await _stopSyncing();
    await db.writeTransaction((tx) async {
      final tables = await tx.getAll(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
      );
      for (final row in tables) {
        await tx.execute('DROP TABLE IF EXISTS "${row['name']}"');
      }
    });
    SyncLogger.log('Local database emptied, rebuilding the schema');
    await abstractPregeneratedMigrations.migrations.migrate(db);
    await _ensureTableRegistration(db, 'RulesBoard');
    await _ensureTableRegistration(db, 'Archive');
    _startSyncer();
    notifyListeners();
  }

  // -----------------------------------------------------------------------
  // System tables syncing_table registration
  // -----------------------------------------------------------------------

  Future<void> _ensureTableRegistration(
    SqliteDatabase db,
    String tableName,
  ) async {
    try {
      final existing = await db.getAll(
        'SELECT 1 FROM syncing_table WHERE entity_name = ? LIMIT 1',
        [tableName],
      );
      if (existing.isNotEmpty) {
        return;
      }

      final result = await _requestLatestTableTs(tableName);

      // If server request failed (network error, auth error, etc), schedule retry
      if (result.hasError) {
        SyncLogger.log(
          'Failed to get $tableName timestamp from server: ${result.error}',
          error: result.error,
        );
        _scheduleTableRetry(db, tableName);
        return;
      }

      // Server responded successfully - register with the timestamp (which can be null for empty collections)
      await db.execute(
        'INSERT INTO syncing_table (_id, entity_name, last_received_ts) VALUES (?, ?, ?)',
        [ObjectId().hexString, tableName, result.timestamp],
      );
      SyncLogger.log(
        'Successfully registered $tableName with ts: ${result.timestamp}',
      );
    } catch (e, st) {
      SyncLogger.log(
        'Error ensuring $tableName registration: $e',
        error: e,
        stackTrace: st,
      );
      _scheduleTableRetry(db, tableName);
    }
  }

  Future<_TimestampResult> _requestLatestTableTs(String tableName) async {
    if (_serverUrl == null) {
      return _TimestampResult(
        hasError: true,
        error: 'Server URL not configured',
      );
    }

    try {
      final uri = Uri.parse(
        '$_serverUrl/latest-ts',
      ).replace(queryParameters: {'name': tableName});
      final headers = {'appid': abstractSyncConstants.appId};
      if (_authToken != null) {
        headers['authorization'] = _authToken!;
      }

      final res = await http.get(uri, headers: headers);

      if (res.statusCode == 200) {
        final body = jsonDecode(res.body);
        // Successfully got response - timestamp can be null if collection is empty
        return _TimestampResult(
          hasError: false,
          timestamp: body['ts'] as String?,
        );
      } else {
        // Server responded with error status
        return _TimestampResult(
          hasError: true,
          error: 'Server returned status ${res.statusCode}',
        );
      }
    } catch (e) {
      // Network or other error
      return _TimestampResult(hasError: true, error: e.toString());
    }
  }

  void _scheduleTableRetry(SqliteDatabase db, String tableName) {
    _retryTimers[tableName]?.cancel();
    _retryTimers[tableName] = Timer(const Duration(seconds: 30), () async {
      await _ensureTableRegistration(db, tableName);
    });
  }

  Stream<List> watch(
    String sql, {
    List<Object?>? parameters,
    required List<String> triggerOnTables,
  }) {
    if (_db == null) throw Exception('Database not initialized');
    if (parameters == null) {
      return _db!.watch(sql, triggerOnTables: triggerOnTables);
    }
    return _db!.watch(
      sql,
      parameters: parameters,
      triggerOnTables: triggerOnTables,
    );
  }

  Future<ResultSet> getAll(String sql, [List<Object?>? parameters]) {
    if (_db == null) throw Exception('Database not initialized');
    if (parameters == null) {
      return _db!.getAll(sql);
    }
    return _db!.getAll(sql, parameters);
  }

  Future<void> execute(String sql, [List<Object?>? parameters]) async {
    if (_db == null) throw Exception('Database not initialized');
    if (parameters == null) {
      await _db!.execute(sql);
    } else {
      await _db!.execute(sql, parameters);
    }
  }

  Future<void> executeBatch(
    String sql,
    List<List<Object?>> parameterSets,
  ) async {
    if (_db == null) throw Exception('Database not initialized');
    await _db!.executeBatch(sql, parameterSets);
  }

  Future<Row?> get(String sql, [List<Object?>? parameters]) async {
    if (_db == null) throw Exception('Database not initialized');
    if (parameters == null) {
      return _db!.get(sql);
    }
    return _db!.get(sql, parameters);
  }

  Future<Row?> getOptional(String sql, [List<Object?>? parameters]) async {
    if (_db == null) throw Exception('Database not initialized');
    if (parameters == null) {
      return _db!.getOptional(sql);
    }
    return _db!.getOptional(sql, parameters);
  }

  Future<T> readTransaction<T>(
    Future<T> Function(SqliteReadContext tx) callback,
  ) async {
    if (_db == null) throw Exception('Database not initialized');
    return _db!.readTransaction(callback);
  }

  Future<void> write({
    required String tableName,
    required Map data,
    SqliteWriteContext? tx,
  }) async {
    final db = tx ?? _db;
    if (data['_id'] == null) data['_id'] = ObjectId().hexString;

    // Remove ts field if user tries to set it - only server can set ts
    final sanitizedData = Map.from(data)..remove('ts');

    final columns = sanitizedData.keys.toList();
    final values = sanitizedData.values.toList();
    final placeholders = List.filled(columns.length, '?').join(', ');
    final updatePlaceholders = columns.map((c) => '$c = ?').join(', ');
    final sql =
        '''
      INSERT INTO "$tableName" (${columns.join(', ')}, is_unsynced)
      VALUES ($placeholders, 1)
      ON CONFLICT(_id) DO UPDATE SET $updatePlaceholders, is_unsynced = 1
    ''';
    await db!.execute(sql, [...values, ...values]);
    if (tx == null &&
        abstractMetaEntity.syncableColumnsList.containsKey(tableName)) {
      _addToSyncQueue(
        SyncQueueItem(
          method: 'sendUnsynced',
          arguments: {'tableName': tableName},
        ),
      );
    }
  }

  Future<T> writeTransaction<T>({
    required List<String> affectedTables,
    required Future<T> Function(SqliteWriteContext tx) callback,
  }) async {
    if (_db == null) throw Exception('Database not initialized');
    final result = await _db!.writeTransaction(callback);

    // Queue sync only for syncable tables
    for (final tableName in affectedTables) {
      if (abstractMetaEntity.syncableColumnsList.containsKey(tableName)) {
        _addToSyncQueue(
          SyncQueueItem(
            method: 'sendUnsynced',
            arguments: {'tableName': tableName},
          ),
        );
      }
    }

    return result;
  }

  Future<void> delete({required String tableName, required String id}) async {
    await _db!.writeTransaction((tx) async {
      // First get the document data before deleting
      final docs = await tx.getAll('SELECT * FROM "$tableName" WHERE _id = ?', [
        id,
      ]);

      if (docs.isEmpty) {
        throw Exception('Document not found for deletion: $id in $tableName');
      }

      final docData = docs.first;

      // Delete the original document
      await tx.execute('DELETE FROM "$tableName" WHERE _id = ?', [id]);

      // Create Archive entry
      await tx.execute(
        'INSERT INTO Archive (_id, id, name, data, is_unsynced) VALUES (?, ?, ?, ?, 1)',
        [
          ObjectId().hexString, // New Archive _id
          id, // Original document's _id goes in id field
          tableName, // Entity name goes in name field
          jsonEncode(docData), // Complete document data as JSON
        ],
      );
    });

    // Only need to sync Archive table since it has the new unsynced entry
    _addToSyncQueue(
      SyncQueueItem(
        method: 'sendUnsynced',
        arguments: {'tableName': 'Archive'},
      ),
    );
  }

  Future<SqliteDatabase> _openDatabase() async {
    final path = await _getDatabasePath('$userId/sync.db');
    SyncLogger.log('Database path: $path');
    return SqliteDatabase(
      path: path,
      options: SqliteOptions(
        webSqliteOptions: WebSqliteOptions(
          wasmUri: 'sqlite3.wasm',
          workerUri: 'db_worker.js',
        ),
      ),
    );
  }

  Future<String> _getDatabasePath(String name) async {
    String base = '';
    if (!kIsWeb) {
      final dir = await getApplicationDocumentsDirectory();
      base = dir.path;
    }
    final full = p.join(base, name);
    final dir = Directory(p.dirname(full));
    if (!await dir.exists()) await dir.create(recursive: true);
    return full;
  }

  Future<void> _fetchData({
    required String name,
    String? lastReceivedTs,
    required int pageSize,
    required Future<void> Function(Map<String, dynamic>) onData,
  }) async {
    final q = {'name': name, 'pageSize': pageSize.toString()};
    if (lastReceivedTs != null) q['ts'] = lastReceivedTs;
    final uri = Uri.parse('$_serverUrl/data').replace(queryParameters: q);
    final headers = {'appid': abstractSyncConstants.appId};
    if (_authToken != null) {
      headers['authorization'] = _authToken!;
    }

    SyncLogger.log('[$name] _fetchData: GET $uri');
    final res = await http.get(uri, headers: headers);
    SyncLogger.log(
      '[$name] _fetchData: Response status ${res.statusCode}, body length: ${res.body.length}',
    );
    if (res.statusCode == 200) {
      SyncLogger.log('[$name] _fetchData: Parsing response in isolate...');
      final data = await compute(_parseJsonInIsolate, res.body);
      SyncLogger.log(
        '[$name] _fetchData: Parse complete, data keys: ${data.keys.toList()}, data count: ${(data['data'] as List?)?.length ?? 0}',
      );
      SyncLogger.log('[$name] _fetchData: Calling onData callback...');
      await onData(data);
      SyncLogger.log('[$name] _fetchData: onData callback complete');
    } else {
      SyncLogger.log('HTTP Error ${res.statusCode} for $uri');
      SyncLogger.log('Response body: ${res.body}');
      throw Exception(
        'Failed to fetch data: HTTP ${res.statusCode} - ${res.body}',
      );
    }
  }

  // Queue management methods
  void _addToSyncQueue(SyncQueueItem item) {
    // Check if identical item already exists in queue
    if (_syncQueue.contains(item)) {
      SyncLogger.log('Sync operation already in queue: ${item.method}');
      return;
    }

    _syncQueue.add(item);
    SyncLogger.log('Added to sync queue: ${item.method}');

    // Start processing if not already running
    if (!isProcessingQueue.value) {
      _processQueue();
    }
  }

  Future<void> _processQueue() async {
    if (isProcessingQueue.value || _db == null) return;

    isProcessingQueue.value = true;

    while (_syncQueue.isNotEmpty && _db != null) {
      final item = _syncQueue.removeAt(0);
      SyncLogger.log('Processing queue item: ${item.method}');

      try {
        if (item.method == 'fullSync') {
          await fullSync();
        } else if (item.method == 'syncTable') {
          final tableName = item.arguments['tableName'] as String;
          await syncTable(tableName);
        } else if (item.method == 'sendUnsynced') {
          final tableName = item.arguments['tableName'] as String;
          await _sendUnsyncedForTable(tableName);
        }
        // Add more methods here as needed
      } catch (e, stackTrace) {
        SyncLogger.log(
          'Error processing queue item ${item.method}: $e',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }

    isProcessingQueue.value = false;
    SyncLogger.log('Queue processing complete');
  }

  /// Sends this table's unsynced rows and fetches what is new. An app may call it
  /// at any moment, outside the queue, to have a table now rather than in its turn.
  Future<void> syncTable(String tableName) {
    final previous = _tableSyncs[tableName];
    final run = previous == null
        ? _syncTableNow(tableName)
        : previous
              .then<void>((_) {}, onError: (Object _, StackTrace _) {})
              .then((_) => _syncTableNow(tableName));
    _tableSyncs[tableName] = run;
    run.whenComplete(() {
      if (identical(_tableSyncs[tableName], run)) _tableSyncs.remove(tableName);
    }).ignore();
    return run;
  }

  Future<void> _syncTableNow(String tableName) async {
    SyncLogger.log('Starting sync for table: $tableName');

    // First send any unsynced data for this table
    SyncLogger.log('[$tableName] Step 1: Sending unsynced data...');
    bool sendSuccess = false;
    int retryCount = 0;
    while (!sendSuccess && retryCount < 3) {
      SyncLogger.log(
        '[$tableName] Calling _sendUnsyncedForTable (attempt ${retryCount + 1})...',
      );
      sendSuccess = await _sendUnsyncedForTable(tableName);
      SyncLogger.log(
        '[$tableName] _sendUnsyncedForTable returned: $sendSuccess',
      );
      if (!sendSuccess) {
        retryCount++;
        SyncLogger.log(
          'Retry $retryCount for sending unsynced data for $tableName',
        );
      }
    }

    if (!sendSuccess) {
      SyncLogger.log(
        'Failed to send unsynced data for $tableName after retries',
      );
      return;
    }
    SyncLogger.log('[$tableName] Step 1 complete: Unsynced data sent');

    // Get the last received timestamp for this table
    SyncLogger.log(
      '[$tableName] Step 2: Getting last_received_ts from syncing_table...',
    );
    final syncingInfo = await _db!.getAll(
      'SELECT * FROM syncing_table WHERE entity_name = ?',
      [tableName],
    );

    if (syncingInfo.isEmpty) {
      SyncLogger.log('Table $tableName not found in syncing_table');
      return;
    }

    final table = syncingInfo.first;
    int page = _fetchPageSize;
    bool more = true;
    String? ts = table['last_received_ts']?.toString() ?? '';

    SyncLogger.log('[$tableName] Step 2 complete: Initial TS = "$ts"');
    SyncLogger.log('[$tableName] Step 3: Starting fetch loop...');

    while (more && _db != null) {
      SyncLogger.log('[$tableName] Fetching with ts: "$ts", page: $page');
      await _fetchData(
        name: tableName,
        lastReceivedTs: ts,
        pageSize: page,
        onData: (resp) async {
          SyncLogger.log(
            '[$tableName] onData: Got response, starting transaction',
          );
          var syncAgain = false;
          await _db!.writeTransaction((tx) async {
            // Check for new unsynced data that appeared during fetch
            SyncLogger.log('[$tableName] onData: Checking unsynced...');
            final unsynced = await tx.getAll(
              'select * from "$tableName" where is_unsynced = 1',
            );
            SyncLogger.log(
              '[$tableName] onData: Unsynced check complete: ${unsynced.length} records',
            );

            if (unsynced.isNotEmpty) {
              SyncLogger.log(
                '[$tableName] onData: Found ${unsynced.length} unsynced records, syncing the table again',
              );
              more = false;
              syncAgain = true;
              return;
            }

            SyncLogger.log(
              '[$tableName] onData: Processing ${resp['data']?.length ?? 0} rows',
            );

            if ((resp['data']?.length ?? 0) == 0) {
              SyncLogger.log(
                '[$tableName] onData: No data received, stopping fetch',
              );
              more = false;
              return;
            }

            final pk = '_id';
            final cols = abstractMetaEntity.syncableColumnsList[tableName]!;
            final placeholders = List.filled(cols.length, '?').join(', ');
            final updates = cols
                .where((c) => c != pk)
                .map((c) => '$c = excluded.$c')
                .join(', ');
            final sql =
                '''
INSERT INTO "$tableName" (${cols.join(', ')}) VALUES ($placeholders)
ON CONFLICT($pk) DO UPDATE SET $updates;
''';
            final data = List<Map<String, dynamic>>.from(resp['data']);
            SyncLogger.log(
              '[$tableName] onData: Inserting ${data.length} rows, last ts: ${data.last['ts']}',
            );

            final batch = data
                .map<List<Object?>>(
                  (e) => cols.map<Object?>((c) => e[c]).toList(),
                )
                .toList();
            SyncLogger.log('[$tableName] onData: Executing batch insert...');
            await tx.executeBatch(sql, batch);
            SyncLogger.log('[$tableName] onData: Batch insert complete');

            SyncLogger.log('[$tableName] onData: Updating syncing_table...');
            await tx.execute(
              'UPDATE syncing_table SET last_received_ts = ? WHERE entity_name = ?',
              [data.last['ts'], tableName],
            );
            SyncLogger.log('[$tableName] onData: syncing_table updated');

            if (data.length < page) {
              more = false;
              SyncLogger.log(
                '[$tableName] onData: Last page received (${data.length} < $page)',
              );
            } else {
              ts = data.last['ts'];
              SyncLogger.log(
                '[$tableName] onData: More pages expected, next ts: $ts',
              );
            }
          });
          SyncLogger.log('[$tableName] onData: Transaction complete');
          // The table is synced again to send the new unsynced rows and read
          // this answer once more. Asked for here, the transaction over: a queue
          // at rest starts at once, and what it starts inside a write
          // transaction runs in that transaction's zone, where sqlite_async
          // refuses every statement on the database (LockError). The sync was
          // then dropped, whenever an app had called syncTable itself.
          if (syncAgain) {
            _addToSyncQueue(
              SyncQueueItem(
                method: 'syncTable',
                arguments: {'tableName': tableName},
              ),
            );
          }
        },
      );
      SyncLogger.log('[$tableName] Fetch iteration complete, more: $more');
    }

    // Process special tables after sync
    if (tableName == 'Archive') {
      SyncLogger.log('Processing Archive entries');
      await _processArchive();
    } else if (tableName == 'RulesBoard') {
      SyncLogger.log('Processing RulesBoard entries');
      await _processRulesBoard();
    }

    SyncLogger.log('Table $tableName sync complete');
  }

  Future<void> fullSync() async {
    SyncLogger.log('Starting full sync cycle');

    try {
      final tables = await _db!.getAll('select * from syncing_table');
      SyncLogger.log('Found ${tables.length} tables to sync');
      SyncLogger.log(
        'Tables: ${tables.map((t) => t['entity_name']).join(', ')}',
      );

      // Sync each table (including Archive and RulesBoard which will be processed internally)
      int tableIndex = 0;
      for (var table in tables) {
        tableIndex++;
        final tableName = table['entity_name'] as String;
        SyncLogger.log(
          '>>> SYNC [$tableIndex/${tables.length}] Starting: $tableName',
        );
        try {
          await syncTable(tableName);
          SyncLogger.log(
            '>>> SYNC [$tableIndex/${tables.length}] Completed: $tableName',
          );
        } catch (e, stackTrace) {
          SyncLogger.log(
            '>>> SYNC [$tableIndex/${tables.length}] FAILED: $tableName - $e',
            error: e,
            stackTrace: stackTrace,
          );
          // Continue with next table instead of stopping entire sync
        }
        await _runQueuedTableSyncs();
      }

      SyncLogger.log('End of sync cycle');
    } catch (e, stackTrace) {
      SyncLogger.log(
        'Error during full sync: $e',
        error: e,
        stackTrace: stackTrace,
      );
    }

    SyncLogger.log('Full sync complete');
  }

  /// The table syncs waiting in the queue: a live update that came during the full
  /// sync reaches the phone after the table in hand, not after the last one.
  Future<void> _runQueuedTableSyncs() async {
    while (_db != null) {
      final index = _syncQueue.indexWhere((item) => item.method == 'syncTable');
      if (index < 0) return;
      final item = _syncQueue.removeAt(index);
      final tableName = item.arguments['tableName'] as String;
      SyncLogger.log('Queued table during the full sync: $tableName');
      try {
        await syncTable(tableName);
      } catch (e, stackTrace) {
        SyncLogger.log(
          'Error syncing queued table $tableName: $e',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }

  // -----------------------------------------------------------------------
  // Archive handling
  // -----------------------------------------------------------------------

  Future<void> _processArchive() async {
    // Ensure DB is available
    final dbLocal = _db;
    if (dbLocal == null) return;

    SyncLogger.log('Starting Archive processing...');

    await dbLocal.writeTransaction((tx) async {
      // Only process synced Archive entries (is_unsynced = 0 or NULL)
      // Unsynced entries should remain in the table for later sync
      final archiveEntries = await tx.getAll(
        'SELECT * FROM Archive WHERE is_unsynced = 0 OR is_unsynced IS NULL ORDER BY ts ASC',
      );

      if (kDebugMode) {
        SyncLogger.log(
          'Found ${archiveEntries.length} synced Archive entries to process',
        );
      }

      if (archiveEntries.isEmpty) return; // nothing to process

      // Process each synced Archive entry
      for (var entry in archiveEntries) {
        if (kDebugMode) {
          SyncLogger.log('Processing Archive entry: ${entry['_id']}');
        }

        final entityName = entry['name'];
        final entityId = entry['id'];

        if (entityName == null || entityId == null) {
          if (kDebugMode) {
            SyncLogger.log('Skipping malformed entry: missing name or id');
          }
          continue;
        }

        // Check if the table exists in syncing_table
        final tableExists = await tx.getAll(
          'SELECT 1 FROM syncing_table WHERE entity_name = ? LIMIT 1',
          [entityName],
        );

        if (tableExists.isEmpty) {
          if (kDebugMode) {
            SyncLogger.log(
              'Skipping delete for $entityName - table not in syncing_table',
            );
          }
          continue;
        }

        if (kDebugMode) {
          SyncLogger.log('Deleting $entityId from $entityName');
        }

        // Delete the referenced document if it exists
        await tx.execute('DELETE FROM "$entityName" WHERE _id = ?', [entityId]);
      }

      // After processing, delete only the synced Archive entries
      if (archiveEntries.isNotEmpty) {
        if (kDebugMode) {
          SyncLogger.log('Clearing processed (synced) Archive entries');
        }
        await tx.execute(
          'DELETE FROM Archive WHERE is_unsynced = 0 OR is_unsynced IS NULL',
        );
      }
    });

    if (kDebugMode) {
      SyncLogger.log('Archive processing complete');
    }
  }

  // -----------------------------------------------------------------------
  // RulesBoard handling
  // -----------------------------------------------------------------------

  Future<void> _processRulesBoard() async {
    // Ensure DB is available
    final dbLocal = _db;
    if (dbLocal == null) return;

    SyncLogger.log('Starting processing...');

    // Step 3: Check if shadow syncing_table exists (indicates resuming)
    final shadowSyncingExists = await dbLocal.getAll(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='syncing_table_shadow'",
    );

    if (shadowSyncingExists.isNotEmpty) {
      SyncLogger.log('Found existing shadow tables, resuming resync...');
      // The app may have been updated since the job started
      await dbLocal.writeTransaction(
        (tx) => ShadowTables.repair(
          tx,
          isSyncable: abstractMetaEntity.syncableColumnsList.containsKey,
        ),
      );
      // Jump to step 6 - process shadow syncing table
      await _processShadowSync(dbLocal);
      return;
    }

    // Fetch ALL RulesBoard entries to process
    final rulesEntries = await dbLocal.getAll(
      'SELECT * FROM RulesBoard ORDER BY ts ASC',
    );

    if (rulesEntries.isEmpty) {
      SyncLogger.log('No entries to process.');
      return;
    }

    SyncLogger.log(
      'Found ${rulesEntries.length} RulesBoard entries to process',
    );

    // Collect all unique table names from all entries
    final Set<String> allTablesToResync = {};
    final List<String> entryIds = [];

    for (final entry in rulesEntries) {
      entryIds.add(entry['_id'] as String);

      final jsonStr = entry['fullResyncCollections'];
      if (jsonStr == null) continue;

      try {
        final decoded = jsonDecode(jsonStr);
        final tables = (decoded as List).whereType<String>().toList();

        // Filter out system tables and add to set
        for (final table in tables) {
          if (table != 'RulesBoard' &&
              table != 'Archive' &&
              table != 'syncing_table') {
            allTablesToResync.add(table);
          }
        }
      } catch (e) {
        SyncLogger.log(
          'Failed to parse fullResyncCollections for entry ${entry['_id']}: $e',
        );
      }
    }

    if (allTablesToResync.isEmpty) {
      SyncLogger.log('No user tables to resync from all RulesBoard entries');
      // Still delete the processed entries
      await dbLocal.writeTransaction((tx) async {
        for (final id in entryIds) {
          await tx.execute('DELETE FROM RulesBoard WHERE _id = ?', [id]);
        }
      });
      return;
    }

    SyncLogger.log('Unique tables to resync: ${allTablesToResync.join(', ')}');

    // Process all unique tables at once
    await _processRulesBoardTables(
      dbLocal,
      allTablesToResync.toList(),
      entryIds,
    );
  }

  Future<void> _processRulesBoardTables(
    SqliteDatabase db,
    List<String> tablesToResync,
    List<String> entryIds,
  ) async {
    SyncLogger.log(
      'Processing ${tablesToResync.length} unique tables from ${entryIds.length} RulesBoard entries',
    );

    // Step 4: Create shadow tables for all unique tables
    await db.writeTransaction((tx) async {
      // Create shadow syncing_table
      await tx.execute('''
        CREATE TABLE IF NOT EXISTS syncing_table_shadow (
          _id TEXT PRIMARY KEY,
          entity_name TEXT UNIQUE,
          last_received_ts TEXT
        )
      ''');

      // Copy relevant entries from syncing_table to shadow with NULL timestamps
      for (final table in tablesToResync) {
        final syncingEntry = await tx.getAll(
          'SELECT * FROM syncing_table WHERE entity_name = ?',
          [table],
        );

        if (syncingEntry.isNotEmpty) {
          await tx.execute(
            'INSERT OR REPLACE INTO syncing_table_shadow (_id, entity_name, last_received_ts) VALUES (?, ?, NULL)',
            [syncingEntry[0]['_id'], table],
          );

          // Create shadow table for entity with proper structure
          await ShadowTables.create(tx, table);
        }
      }

      // Step 5: Delete ALL processed RulesBoard entries at once
      for (final id in entryIds) {
        await tx.execute('DELETE FROM RulesBoard WHERE _id = ?', [id]);
      }
    });

    // Step 6: Process shadow sync
    await _processShadowSync(db);
  }

  Future<void> _processShadowSync(SqliteDatabase db) async {
    if (kDebugMode) {
      SyncLogger.log('Processing shadow sync...');
    }

    // Get tables to sync from shadow syncing_table
    final shadowTables = await db.getAll('SELECT * FROM syncing_table_shadow');

    for (final shadowEntry in shadowTables) {
      final tableName = shadowEntry['entity_name'] as String;
      final lastTs = shadowEntry['last_received_ts'] as String?;

      if (kDebugMode) {
        SyncLogger.log('Syncing shadow table: $tableName from ts: $lastTs');
      }

      // Download data into shadow table using existing sync logic
      await _syncTableIntoShadow(db, tableName, lastTs);
    }

    // Step 7: Compare and clean up
    await _compareAndCleanup(db, shadowTables);
  }

  Future<void> _syncTableIntoShadow(
    SqliteDatabase db,
    String tableName,
    String? initialTs,
  ) async {
    int pageSize = _fetchPageSize;
    bool hasMore = true;
    String? currentTs =
        initialTs ?? ''; // Convert null to empty string like normal sync does

    if (kDebugMode) {
      SyncLogger.log(
        'Starting shadow sync for $tableName with initialTs: $initialTs (using: $currentTs)',
      );
    }

    while (hasMore && _db != null) {
      try {
        await _fetchData(
          name: tableName,
          lastReceivedTs: currentTs,
          pageSize: pageSize,
          onData: (resp) async {
            await db.writeTransaction((tx) async {
              final data = List<Map<String, dynamic>>.from(resp['data'] ?? []);

              if (kDebugMode) {
                SyncLogger.log(
                  'Shadow sync $tableName: received ${data.length} records',
                );
              }

              if (data.isEmpty) {
                hasMore = false;
                return;
              }

              // Get column info
              final cols = abstractMetaEntity.syncableColumnsList[tableName]!;
              final pk = '_id';
              final placeholders = List.filled(cols.length, '?').join(', ');
              final updates = cols
                  .where((c) => c != pk)
                  .map((c) => '$c = excluded.$c')
                  .join(', ');

              // Insert data into shadow table
              final sql =
                  '''
INSERT INTO "${tableName}_shadow" (${cols.join(', ')}) VALUES ($placeholders)
ON CONFLICT($pk) DO UPDATE SET $updates;
''';

              final batch = data
                  .map<List<Object?>>(
                    (e) => cols.map<Object?>((c) => e[c]).toList(),
                  )
                  .toList();

              await tx.executeBatch(sql, batch);

              // Update progress with last timestamp
              if (data.isNotEmpty) {
                currentTs = data.last['ts']?.toString();
                await tx.execute(
                  'UPDATE syncing_table_shadow SET last_received_ts = ? WHERE entity_name = ?',
                  [currentTs, tableName],
                );
              }

              // Check if we need to continue
              hasMore = data.length >= pageSize;
            });
          },
        );

        if (!hasMore) break;
      } catch (e) {
        if (kDebugMode) {
          SyncLogger.log('Error syncing shadow table $tableName: $e', error: e);
        }
        rethrow;
      }
    }
  }

  /// Replaces each table of the job with what was downloaded into its shadow.
  ///
  /// A row waiting to be sent stays as it is: the server has not seen it, and
  /// the download holds the server's version of it, or none. The table is
  /// replaced around such rows, and synced once more after the job, which sends
  /// them and reads on from where the table stood, as after any send.
  ///
  /// Until 2.11.1 a table with such a row was left out "to resume", while the
  /// shadows were dropped all the same and the RulesBoard rows were gone: the
  /// download was lost, the table kept the rows the server no longer has and
  /// never got those only a whole download brings. On a phone the job runs in
  /// the queue, so the send of a row written while it downloads waits behind
  /// it, and the row is still unsynced here.
  Future<void> _compareAndCleanup(
    SqliteDatabase db,
    List<Map<String, dynamic>> shadowTables,
  ) async {
    final keptUnsyncedRows = <String>[];

    // Replace original tables with shadow tables
    await db.writeTransaction((tx) async {
      for (final shadowEntry in shadowTables) {
        final tableName = shadowEntry['entity_name'] as String;

        if (kDebugMode) {
          // Debug: count records in both tables
          final originalCount = await tx.getAll(
            'SELECT COUNT(*) as count FROM "$tableName"',
          );
          final shadowCount = await tx.getAll(
            'SELECT COUNT(*) as count FROM "${tableName}_shadow"',
          );
          SyncLogger.log(
            '$tableName - Original: ${originalCount[0]['count']} records, Shadow: ${shadowCount[0]['count']} records',
          );
        }

        // Check for unsynced data one more time in this specific table
        final unsyncedCheck = await tx.getAll(
          'SELECT 1 FROM "$tableName" WHERE is_unsynced = 1 LIMIT 1',
        );
        final keepsUnsynced = unsyncedCheck.isNotEmpty;

        if (kDebugMode) {
          SyncLogger.log(
            keepsUnsynced
                ? 'Found unsynced data in $tableName: replacing the table around those rows'
                : 'Truncating $tableName and copying from shadow',
          );
        }

        // Every row but those waiting to be sent goes. The WHERE clause also
        // matters when all of them go: SQLite truncates a table on a DELETE
        // without one, and a truncation does not notify the watch streams.
        await tx.execute('DELETE FROM "$tableName" WHERE is_unsynced IS NOT 1');

        // Copy all data from shadow to original, but for the rows kept above
        final columns = await tx.getAll('PRAGMA table_info("$tableName")');
        final columnNames = columns.map((c) => '"${c['name']}"').join(', ');

        await tx.execute('''
          INSERT INTO "$tableName" ($columnNames)
          SELECT $columnNames FROM "${tableName}_shadow" AS downloaded
          WHERE NOT EXISTS (
            SELECT 1 FROM "$tableName" AS kept WHERE kept._id = downloaded._id
          )
        ''');

        if (keepsUnsynced) {
          // Its last_received_ts stays where it was. The download may hold a
          // newer version of a kept row, and the read that follows the send
          // must still bring it: with the shadow's ts it would be passed over,
          // and a change the server refused would stay on this device.
          keptUnsyncedRows.add(tableName);
          continue;
        }

        // Update syncing_table with last_received_ts from shadow
        final shadowSyncInfo = await tx.getAll(
          'SELECT last_received_ts FROM syncing_table_shadow WHERE entity_name = ?',
          [tableName],
        );

        if (shadowSyncInfo.isNotEmpty) {
          final shadowTs = shadowSyncInfo[0]['last_received_ts'];
          await tx.execute(
            'UPDATE syncing_table SET last_received_ts = ? WHERE entity_name = ?',
            [shadowTs, tableName],
          );

          if (kDebugMode) {
            SyncLogger.log('Updated $tableName last_received_ts to: $shadowTs');
          }
        }
      }
    });

    // Step 9: Drop shadow tables
    await _dropShadowTables(db, shadowTables);

    // Step 10: Sync the tables that kept unsynced rows. Asked for here, with the
    // job done and no transaction open (see _syncTableNow on why not inside
    // one). A send that fails ends that sync, and the rows wait for the next.
    for (final tableName in keptUnsyncedRows) {
      _addToSyncQueue(
        SyncQueueItem(method: 'syncTable', arguments: {'tableName': tableName}),
      );
    }
  }

  Future<void> _dropShadowTables(
    SqliteDatabase db,
    List<Map<String, dynamic>> shadowTables,
  ) async {
    await db.writeTransaction((tx) async {
      // Drop entity shadow tables
      for (final shadowEntry in shadowTables) {
        final tableName = shadowEntry['entity_name'] as String;
        await tx.execute('DROP TABLE IF EXISTS "${tableName}_shadow"');
      }
      // Drop shadow syncing_table
      await tx.execute('DROP TABLE IF EXISTS syncing_table_shadow');
    });
  }

  Future<bool> _sendUnsyncedForTable(String tableName) async {
    final db = _db!;
    SyncLogger.log(
      '[$tableName] _sendUnsyncedForTable: Querying unsynced rows...',
    );
    final rows = await db.getAll(
      'select ${abstractMetaEntity.syncableColumnsString[tableName]} from "$tableName" where is_unsynced = 1',
    );
    SyncLogger.log(
      '[$tableName] _sendUnsyncedForTable: Found ${rows.length} unsynced rows',
    );

    if (rows.isEmpty) {
      SyncLogger.log(
        '[$tableName] _sendUnsyncedForTable: No unsynced data, returning success',
      );
      return true; // Nothing to send, success
    }

    final uri = Uri.parse('$_serverUrl/data');
    final headers = {
      'Content-Type': 'application/json',
      'appid': abstractSyncConstants.appId,
    };
    if (_authToken != null) {
      headers['authorization'] = _authToken!;
    }

    SyncLogger.log(
      '[$tableName] _sendUnsyncedForTable: POSTing ${rows.length} rows to server...',
    );
    final res = await http.post(
      uri,
      headers: headers,
      body: jsonEncode({'name': tableName, 'data': jsonEncode(rows)}),
    );
    SyncLogger.log(
      '[$tableName] _sendUnsyncedForTable: POST response status: ${res.statusCode}',
    );

    if (res.statusCode != 200) {
      SyncLogger.log(
        'Failed to send unsynced for $tableName: ${res.statusCode}',
      );
      SyncLogger.log('[$tableName] Response body: ${res.body}');
      return false;
    }

    // What the server stored for each row: its ts, and from servers that send
    // it the row itself, with what a hook or the server filled (a number, cts).
    final replies = SentRows.parseReplies(res.body);
    if (replies.isNotEmpty) {
      SyncLogger.log(
        'Received ${replies.length} replies from server for $tableName',
      );
    }

    final columns = abstractMetaEntity.syncableColumnsList[tableName]!
        .map((column) => column.toString())
        .toList();
    final success = await db.writeTransaction(
      (tx) => SentRows.apply(
        tx,
        tableName: tableName,
        columns: columns,
        sent: [for (final row in rows) Map<String, Object?>.from(row)],
        replies: replies,
      ),
    );
    if (!success) {
      SyncLogger.log('Data changed during send for $tableName, needs retry');
    }
    return success;
  }

  Future<void> _startSyncer() async {
    if (_sseConnected) return;
    final uri = Uri.parse('$_serverUrl/events');

    // Close previous client if exists
    _sseClient?.close();
    _sseClient = http.Client();

    void handleError() {
      SyncLogger.log('SSE connection lost, retrying in 5 seconds...');
      _sseConnected = false;
      _eventSubscription?.cancel();
      _eventSubscription = null;
      _sseClient?.close();
      _sseClient = null;
      Future.delayed(const Duration(seconds: 5), _startSyncer);
    }

    try {
      final request = http.Request('GET', uri)
        ..headers['Accept'] = 'text/event-stream'
        ..headers['appid'] = abstractSyncConstants.appId;
      if (_authToken != null) {
        request.headers['authorization'] = _authToken!;
      }
      final res = await _sseClient!.send(request);
      if (res.statusCode == 200) {
        _sseConnected = true;
        SyncLogger.log('SSE connected successfully to $_serverUrl/events');
        _addToSyncQueue(SyncQueueItem(method: 'fullSync'));
        _eventSubscription = res.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
              (e) {
                if (e.startsWith('data:')) {
                  // Extract table name from SSE message (format: "data: TableName")
                  final tableName = e.substring(5).trim();
                  if (tableName.isNotEmpty) {
                    SyncLogger.log('SSE event for table: $tableName');
                    _addToSyncQueue(
                      SyncQueueItem(
                        method: 'syncTable',
                        arguments: {'tableName': tableName},
                      ),
                    );
                  }
                }
              },
              onError: (e) {
                SyncLogger.log('SSE stream error: $e', error: e);
                handleError();
              },
              onDone: () {
                SyncLogger.log('SSE stream closed by server');
                handleError();
              },
              cancelOnError: false,
            );
      } else {
        SyncLogger.log('SSE connection failed with status ${res.statusCode}');
        handleError();
      }
    } catch (e) {
      SyncLogger.log('Error starting SSE: $e', error: e);
      handleError();
    }
  }

  @override
  void dispose() {
    isProcessingQueue.dispose();
    _eventSubscription?.cancel();
    _sseClient?.close();
    _syncQueue.clear();
    isProcessingQueue.value = false;
    _db?.close();
    super.dispose();
  }
}

class BackendWrapper extends InheritedNotifier<BackendNotifier> {
  const BackendWrapper({
    super.key,
    required super.notifier,
    required super.child,
  });

  static BackendNotifier? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BackendWrapper>()?.notifier;
}

class _TimestampResult {
  final bool hasError;
  final String? timestamp;
  final String? error;

  _TimestampResult({required this.hasError, this.timestamp, this.error});
}
