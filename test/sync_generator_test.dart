import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../bin/sync_generator.dart' as generator;

/// What the generator writes for the statements of one step, and whether it
/// says the file needs `_addColumnIfMissing`.
({String text, bool addsColumn}) _write(List<Map<String, dynamic>> objects) {
  final buffer = StringBuffer();
  final addsColumn = generator.generateSqlExecutionCode(
    objects,
    buffer,
    8,
    'client_migration',
    2,
  );
  return (text: buffer.toString(), addsColumn: addsColumn);
}

Map<String, dynamic> _execute(String sql) => {'type': 'execute', 'sql': sql};

/// The statement as the generator wrote every `execute` before.
String _plain(String sql) => "        await tx.execute(r'''$sql''');\n";

const _createThing = 'CREATE TABLE "Thing" (\n  "_id" TEXT PRIMARY KEY,\n  "name" TEXT\n);';
const _createThingWithCts =
    'CREATE TABLE "Thing" (\n  "_id" TEXT PRIMARY KEY,\n  "name" TEXT,\n  "cts" INTEGER\n);';

Map<String, dynamic> _model(
  int version,
  List<Map<String, dynamic>> step, {
  required String create,
  required List<String> fields,
}) => {
  'app_id': 'test.app',
  'version': version,
  'client_migration': step,
  'client_create': [_execute(create)],
  'model_with_client_defaults': {
    'entities': [
      {
        'name': 'Thing',
        'is_syncable': true,
        'fields': [
          for (final field in fields) {'name': field, 'type': 'string'},
        ],
      },
    ],
  },
};

/// The file for [_createThing] alone, as the generator has always written it.
const _fileWithoutAddedColumn = r"""
import 'package:sqlite_async/sqlite_async.dart';
import 'package:sistemium_sync_flutter/sync_abstract.dart';

class SyncConstants extends AbstractSyncConstants {
  @override
  final String appId = 'test.app';
}

class PregeneratedMigrations extends AbstractPregeneratedMigrations {
  @override
  final SqliteMigrations migrations = SqliteMigrations()
    ..add(SqliteMigration(
      1,
      (tx) async {
        await tx.execute(r'''CREATE TABLE "Thing" (
  "_id" TEXT PRIMARY KEY,
  "name" TEXT
);''');
      },
    ))
    ..createDatabase = SqliteMigration(
      1,
      (tx) async {
        await tx.execute(r'''CREATE TABLE "Thing" (
  "_id" TEXT PRIMARY KEY,
  "name" TEXT
);''');
      },
    );
}

class MetaEntity extends AbstractMetaEntity {
  @override
  final Map<String, String> syncableColumnsString = {
    'Thing': '_id, name',
  };
  @override
  final Map<String, List> syncableColumnsList = {
    'Thing': ["_id","name"],
  };
}

""";

/// The file when version 2 adds `Thing.cts`: the step is written with the
/// check, and the helper follows the classes.
const _fileWithAddedColumn = r"""
import 'package:sqlite_async/sqlite_async.dart';
import 'package:sistemium_sync_flutter/sync_abstract.dart';

class SyncConstants extends AbstractSyncConstants {
  @override
  final String appId = 'test.app';
}

class PregeneratedMigrations extends AbstractPregeneratedMigrations {
  @override
  final SqliteMigrations migrations = SqliteMigrations()
    ..add(SqliteMigration(
      1,
      (tx) async {
        await tx.execute(r'''CREATE TABLE "Thing" (
  "_id" TEXT PRIMARY KEY,
  "name" TEXT
);''');
      },
    ))
    ..add(SqliteMigration(
      2,
      (tx) async {
        await _addColumnIfMissing(tx, 'Thing', 'cts', r'''ALTER TABLE "Thing" ADD COLUMN "cts" INTEGER;''');
        await tx.executeBatch(r'''UPDATE "syncing_table" SET last_received_ts = NULL WHERE entity_name = ?;''', [["Thing"]]);
      },
    ))
    ..createDatabase = SqliteMigration(
      2,
      (tx) async {
        await tx.execute(r'''CREATE TABLE "Thing" (
  "_id" TEXT PRIMARY KEY,
  "name" TEXT,
  "cts" INTEGER
);''');
      },
    );
}

class MetaEntity extends AbstractMetaEntity {
  @override
  final Map<String, String> syncableColumnsString = {
    'Thing': '_id, name, cts',
  };
  @override
  final Map<String, List> syncableColumnsList = {
    'Thing': ["_id","name","cts"],
  };
}

/// Adds a column unless the table already has one of that name.
///
/// A field that left the model keeps its column on the device, so a field of
/// that name added again finds the column there. The column that is there is
/// kept as it is.
Future<void> _addColumnIfMissing(
  SqliteWriteContext tx,
  String table,
  String column,
  String sql,
) async {
  final columns = await tx.getAll('PRAGMA table_info("$table")');
  final name = column.toLowerCase();
  if (columns.any((c) => (c['name'] as String).toLowerCase() == name)) return;
  await tx.execute(sql);
}
""";

void main() {
  group('a step that adds a column', () {
    test('is written with the check; the step that follows it is as before', () {
      // Model 106 of vfs_master, as the server stored it.
      final written = _write([
        _execute('ALTER TABLE "ServiceTask" ADD COLUMN "cts" INTEGER;'),
        {
          'type': 'batch',
          'sql': 'UPDATE "syncing_table" SET last_received_ts = NULL WHERE entity_name = ?;',
          'params': [
            ['ServiceTask'],
          ],
        },
      ]);

      expect(
        written.text,
        "        await _addColumnIfMissing(tx, 'ServiceTask', 'cts', r'''ALTER TABLE \"ServiceTask\" ADD COLUMN \"cts\" INTEGER;''');\n"
        "        await tx.executeBatch(r'''UPDATE \"syncing_table\" SET last_received_ts = NULL WHERE entity_name = ?;''', [[\"ServiceTask\"]]);\n",
      );
      expect(written.addsColumn, isTrue);
    });

    test('whatever its type, and with the statement itself unchanged', () {
      for (final definition in ['TEXT', 'INTEGER', 'REAL', 'TEXT UNIQUE']) {
        final sql = 'ALTER TABLE "Order_2" ADD COLUMN "total_sum" $definition;';
        final written = _write([_execute('  $sql\n')]);

        expect(
          written.text,
          "        await _addColumnIfMissing(tx, 'Order_2', 'total_sum', r'''$sql''');\n",
          reason: definition,
        );
        expect(written.addsColumn, isTrue, reason: definition);
      }
    });
  });

  group('everything else is written as before', () {
    test('a table, a batch, a batch without parameters, an unknown type', () {
      final written = _write([
        _execute(_createThing),
        {
          'type': 'batch',
          'sql': 'INSERT INTO "syncing_table" (_id, entity_name) VALUES(?,?) ON CONFLICT(_id) DO NOTHING;',
          'params': [
            ['6600000000000000000000aa', 'Thing'],
          ],
        },
        {'type': 'batch', 'sql': 'DELETE FROM "Thing";', 'params': []},
        {'type': 'other', 'sql': 'DELETE FROM "Thing";'},
      ]);

      expect(
        written.text,
        "        await tx.execute(r'''$_createThing''');\n"
        "        await tx.executeBatch(r'''INSERT INTO \"syncing_table\" (_id, entity_name) VALUES(?,?) ON CONFLICT(_id) DO NOTHING;''', [[\"6600000000000000000000aa\",\"Thing\"]]);\n"
        "        await tx.execute(r'''DELETE FROM \"Thing\";''');\n"
        "        await tx.execute(r'''DELETE FROM \"Thing\";''');\n",
      );
      expect(written.addsColumn, isFalse);
    });

    test('a statement that is not the server\'s own for a new field', () {
      const statements = [
        // Not the server's spelling.
        'alter table "Thing" add column "cts" INTEGER;',
        'ALTER TABLE Thing ADD COLUMN cts INTEGER;',
        // Names that would need escaping in the generated file.
        'ALTER TABLE "Thing" ADD COLUMN "my col" TEXT;',
        'ALTER TABLE "Thing" ADD COLUMN "a\$b" TEXT;',
        'ALTER TABLE "Th\'ing" ADD COLUMN "cts" TEXT;',
        'ALTER TABLE "Thing-2" ADD COLUMN "cts" TEXT;',
        // More, or less, than one whole statement.
        'ALTER TABLE "Thing" ADD COLUMN "cts" TEXT; DROP TABLE "Thing";',
        'ALTER TABLE "Thing" ADD COLUMN "cts" TEXT',
        'ALTER TABLE "Thing" ADD COLUMN "cts";',
        'ALTER TABLE "Thing" RENAME COLUMN "cts" TO "created";',
      ];
      for (final sql in statements) {
        final written = _write([_execute(sql)]);

        expect(written.text, _plain(sql), reason: sql);
        expect(written.addsColumn, isFalse, reason: sql);
      }
    });

    test('a batch that adds a column stays a batch', () {
      final written = _write([
        {
          'type': 'batch',
          'sql': 'ALTER TABLE "Thing" ADD COLUMN "cts" INTEGER;',
          'params': [[]],
        },
      ]);

      expect(
        written.text,
        "        await tx.executeBatch(r'''ALTER TABLE \"Thing\" ADD COLUMN \"cts\" INTEGER;''', [[]]);\n",
      );
      expect(written.addsColumn, isFalse);
    });
  });

  group('the generated file', () {
    late HttpServer server;
    late Directory dir;
    late List<Map<String, dynamic>> models;
    late List<String> printed;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sync_generator_test');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(models));
        await request.response.close();
      });
      printed = [];
    });

    tearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    /// Runs the generator as an app's regeneration command does.
    Future<String> generate() async {
      final output = '${dir.path}/pregenerated.dart';
      await runZoned(
        () => generator.main([
          'http://127.0.0.1:${server.port}',
          'test.app',
          'secret-access-token',
          output,
        ]),
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      return File(output).readAsString();
    }

    test('is as before when no step adds a column: no helper in it', () async {
      models = [
        _model(1, [_execute(_createThing)], create: _createThing, fields: ['_id', 'name']),
      ];

      final file = await generate();

      expect(file, _fileWithoutAddedColumn);
      expect(file, isNot(contains('_addColumnIfMissing')));
    });

    test('has the helper once, after the classes, when a step adds a column', () async {
      models = [
        _model(1, [_execute(_createThing)], create: _createThing, fields: ['_id', 'name']),
        _model(
          2,
          [
            _execute('ALTER TABLE "Thing" ADD COLUMN "cts" INTEGER;'),
            {
              'type': 'batch',
              'sql': 'UPDATE "syncing_table" SET last_received_ts = NULL WHERE entity_name = ?;',
              'params': [
                ['Thing'],
              ],
            },
          ],
          create: _createThingWithCts,
          fields: ['_id', 'name', 'cts'],
        ),
      ];

      final file = await generate();

      expect(file, _fileWithAddedColumn);
      expect(file, endsWith(generator.addColumnIfMissingSource));
      expect('Future<void> _addColumnIfMissing('.allMatches(file), hasLength(1));
    });

    test('is written without printing the access token', () async {
      models = [
        _model(1, [_execute(_createThing)], create: _createThing, fields: ['_id', 'name']),
      ];

      await generate();

      expect(printed, isNotEmpty);
      expect(printed.join('\n'), isNot(contains('secret-access-token')));
      expect(printed.join('\n'), isNot(contains('Authorization')));
    });
  });
}
