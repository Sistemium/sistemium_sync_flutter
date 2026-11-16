import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:objectid/objectid.dart';
// path_provider's own package, not a dependency named in pubspec.yaml: the only
// way to say where the documents directory is when there is no device.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sistemium_sync_flutter/backend_wrapper.dart';
import 'package:sistemium_sync_flutter/sync_abstract.dart';
import 'package:sqlite_async/sqlite_async.dart';

export 'package:sistemium_sync_flutter/backend_wrapper.dart' show BackendNotifier;

/// The library as an app drives it, for a test: its database on disk, a table
/// of the app's own, and a server that answers over HTTP with what the test
/// gave it.

class _Constants extends AbstractSyncConstants {
  @override
  String get appId => 'test.app';
}

/// One table of the app's own, and the tables every schema has.
class _Migrations extends AbstractPregeneratedMigrations {
  @override
  final SqliteMigrations migrations = SqliteMigrations()
    ..add(
      SqliteMigration(1, (tx) async {
        await tx.execute(
          'CREATE TABLE "Thing" ("_id" TEXT PRIMARY KEY, "ts" TIMESTAMP, "is_unsynced" INTEGER, "id" TEXT, "name" TEXT)',
        );
        await tx.execute(
          'CREATE TABLE "RulesBoard" ("_id" TEXT PRIMARY KEY, "ts" TIMESTAMP, "is_unsynced" INTEGER, "userIds" TEXT, "fullResyncCollections" TEXT, "note" TEXT)',
        );
        await tx.execute(
          'CREATE TABLE "Archive" ("_id" TEXT PRIMARY KEY, "ts" TIMESTAMP, "is_unsynced" INTEGER, "id" TEXT, "name" TEXT, "data" TEXT)',
        );
        await tx.execute(
          'CREATE TABLE "syncing_table" ("_id" TEXT PRIMARY KEY, "entity_name" TEXT, "last_received_ts" TIMESTAMP)',
        );
        await tx.execute('INSERT INTO "syncing_table" (_id, entity_name) VALUES (?, ?)', ['thing', 'Thing']);
      }),
    );
}

class _Meta extends AbstractMetaEntity {
  static const _columns = {
    'Thing': ['_id', 'ts', 'id', 'name'],
    'RulesBoard': ['_id', 'ts', 'userIds', 'fullResyncCollections', 'note'],
    'Archive': ['_id', 'ts', 'id', 'name', 'data'],
  };

  @override
  Map<String, List> get syncableColumnsList => _columns;

  @override
  Map<String, String> get syncableColumnsString => {
    for (final table in _columns.entries) table.key: table.value.join(', '),
  };
}

class _DocumentsAt extends PathProviderPlatform {
  _DocumentsAt(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

/// The sync server as the library asks it over HTTP: the rows it has of each
/// table, sent to whoever asks for those after a `ts`, and whether it takes
/// what is posted. What it takes it stores, under a new `ts`; a row posted with
/// another `ts` than the one it has of it, it refuses, as the server does to a
/// change made on an older version.
class SyncServer {
  final _tables = <String, Map<Object?, Map<String, Object?>>>{};
  final _meanwhile = <String, Future<void> Function()>{};
  final _reads = <String, int>{};
  final _posts = <String, int>{};
  final refusedPosts = <String>[];
  bool takesPosts = true;

  /// Whether the server opens the live stream a phone asks for when it signs
  /// in. A phone that has it syncs every table once and then, from its queue,
  /// each table the server names with [says]. Without it nothing is synced but
  /// what a test asks for.
  bool opensLiveStream = false;
  StreamController<List<int>>? _liveStream;
  Completer<void>? _postsHeld;
  int _ts = 0;

  String nextTs() => '2026-11-13T10:00:00.000Z-${(++_ts).toString().padLeft(10, '0')}';

  Map<String, Object?> thing({String name = 'a thing'}) {
    final id = ObjectId().hexString;
    return {'_id': id, 'ts': nextTs(), 'id': 'thing-$id', 'name': name};
  }

  /// The Archive row of a delete: `data` is never sent to a device.
  Map<String, Object?> archiveOf(Object? id, {String name = 'Thing'}) => {
    '_id': ObjectId().hexString,
    'ts': nextTs(),
    'id': id,
    'name': name,
  };

  /// The RulesBoard row that has a device download [tables] again, lists as a
  /// device gets them: as text.
  Map<String, Object?> downloadAgain(List<String> tables) => {
    '_id': ObjectId().hexString,
    'ts': nextTs(),
    'userIds': jsonEncode(['user-1']),
    'fullResyncCollections': jsonEncode(tables),
    'note': 'a test',
  };

  /// The server has [rows] of [table], each in place of what it had under that `_id`.
  void has(String table, List<Map<String, Object?>> rows) {
    final stored = _tables.putIfAbsent(table, () => {});
    for (final row in rows) {
      stored[row['_id']] = row;
    }
  }

  /// The server has the row no more, and tells nobody.
  void hasNoLonger(String table, Object? id) => _tables[table]?.remove(id);

  /// The row of [table] the server has under [id].
  Map<String, Object?>? rowOf(String table, Object? id) => _tables[table]?[id];

  /// What happens on the device while the server is answering its next read of [table].
  void whileFetching(String table, Future<void> Function() happens) => _meanwhile[table] = happens;

  /// The server leaves what is posted unanswered until [answerPosts].
  void holdPosts() => _postsHeld = Completer<void>();

  void answerPosts() {
    _postsHeld?.complete();
    _postsHeld = null;
  }

  /// How many times [table] was read, and how many times rows of it were posted.
  int readsOf(String table) => _reads[table] ?? 0;
  int postsOf(String table) => _posts[table] ?? 0;

  /// Tells the phone over its live stream that [table] changed.
  void says(String table) => _liveStream!.add(utf8.encode('data: $table\n\n'));

  Future<void> close() async => _liveStream?.close();

  http.Client get client => MockClient.streaming((request, body) async {
    if (request.url.pathSegments.last == 'events') {
      // Unless a test wants it the live stream never opens.
      if (!opensLiveStream) return Completer<http.StreamedResponse>().future;
      final liveStream = _liveStream = StreamController<List<int>>();
      return http.StreamedResponse(liveStream.stream, 200, headers: {'content-type': 'text/event-stream'});
    }
    final whole = http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..bodyBytes = await body.toBytes();
    final answer = await _answer(whole);
    return http.StreamedResponse(Stream.value(answer.bodyBytes), answer.statusCode, headers: answer.headers);
  });

  Future<http.Response> _answer(http.Request request) async {
    http.Response json(Object? body) =>
        http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});

    switch (request.url.pathSegments.last) {
      case 'latest-ts':
        return json({'ts': null});
      case 'data' when request.method == 'GET':
        final table = request.url.queryParameters['name']!;
        final after = request.url.queryParameters['ts'] ?? '';
        final pageSize = int.tryParse(request.url.queryParameters['pageSize'] ?? '');
        _reads[table] = readsOf(table) + 1;
        await _meanwhile.remove(table)?.call();
        final rows = [
          for (final row in _tables[table]?.values ?? const <Map<String, Object?>>[])
            if (after.isEmpty || (row['ts'] as String).compareTo(after) > 0) row,
        ]..sort((a, b) => (a['ts'] as String).compareTo(b['ts'] as String));
        return json({'data': pageSize == null ? rows : rows.take(pageSize).toList()});
      case 'data':
        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        final table = posted['name'] as String;
        _posts[table] = postsOf(table) + 1;
        await _postsHeld?.future;
        if (!takesPosts) {
          refusedPosts.add(table);
          return http.Response('not now', 500);
        }
        final results = <Map<String, Object?>>[];
        for (final row in jsonDecode(posted['data'] as String) as List) {
          final theirs = rowOf(table, (row as Map)['_id']);
          if (theirs != null && theirs['ts'] != row['ts']) {
            results.add({'_id': row['_id'], 'ignored': true, 'message': 'ts mismatch'});
            continue;
          }
          final stored = {...Map<String, Object?>.from(row), 'ts': nextTs()};
          has(table, [stored]);
          results.add({'_id': stored['_id'], 'ts': stored['ts']});
        }
        return json({'resuts': results});
    }
    return http.Response('no such route', 404);
  }
}

/// A phone with the library on it and a [server] to sync with. A test file makes
/// one, calls [start] in its `setUp` and [stop] in its `tearDown`.
class TestPhone {
  TestPhone(this.name);

  /// The name of the test's directory.
  final String name;

  late Directory _dir;
  late SyncServer server;
  late BackendNotifier backend;

  Future<void> start() async {
    _dir = await Directory.systemTemp.createTemp(name);
    PathProviderPlatform.instance = _DocumentsAt(_dir.path);
    server = SyncServer();
    backend = BackendNotifier(
      abstractPregeneratedMigrations: _Migrations(),
      abstractSyncConstants: _Constants(),
      abstractMetaEntity: _Meta(),
    );
  }

  Future<void> stop() async {
    await server.close();
    await _dir.delete(recursive: true);
  }

  /// Waits for [happened], which the phone or the server brings about by itself.
  Future<void> until(bool Function() happened, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!happened()) {
      if (DateTime.now().isAfter(deadline)) fail('Never happened: $what');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// What the phone does unasked (a send after a write, a table to sync again)
  /// has come to rest.
  Future<void> idle() => until(() => !backend.isProcessingQueue.value, 'the sync queue coming to rest');

  /// The phone has its live stream ([SyncServer.opensLiveStream]) and has synced
  /// every table once, as it does on connecting. Archive is the last of them.
  Future<void> connected() async {
    await until(() => server.readsOf('Archive') > 0, 'the first sync of every table');
    await idle();
  }

  /// [body] on the phone, signed in. Everything the library asks over HTTP
  /// inside it goes to [server].
  Future<void> signedIn(Future<void> Function() body) {
    return http.runWithClient(() async {
      await backend.initDb(serverUrl: 'http://sync.test/api', userId: 'user-1', authToken: 'token');
      try {
        await body();
      } finally {
        server.answerPosts();
        await idle();
        await backend.deinitDb();
      }
    }, () => server.client);
  }

  /// The server has [rows] of [table], and the phone syncs that table.
  Future<void> pulled(String table, List<Map<String, Object?>> rows) async {
    server.has(table, rows);
    await backend.syncTable(table);
  }

  /// The rows of [table] on the phone, by `_id`.
  Future<Map<Object?, Map<String, Object?>>> rowsOf(String table) async => {
    for (final row in await backend.getAll('SELECT * FROM "$table"')) row['_id']: Map<String, Object?>.from(row),
  };

  /// Where the phone's reading of [table] stands.
  Future<Object?> cursorOf(String table) async {
    final row = await backend.getOptional('SELECT last_received_ts FROM syncing_table WHERE entity_name = ?', [table]);
    return row?['last_received_ts'];
  }

  /// The tables the database has, the library's own among them.
  Future<Set<Object?>> tables() async => {
    for (final row in await backend.getAll("SELECT name FROM sqlite_master WHERE type = 'table'")) row['name'],
  };
}
