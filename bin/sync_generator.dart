import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;

Future<void> main(List<String> args) async {
  if (args.length < 2 || args.length > 4) {
    print('Usage: dart sync_generator.dart <server_url> <app_id> [auth_token] [output_path]');
    exit(1);
  }

  String serverUrl = args[0];
  final targetAppId = args[1];
  final authToken = args.length > 2 ? args[2] : null;
  final outputFilePath = args.length > 3 ? args[3] : 'pregenerated.dart';

  if (serverUrl.endsWith('/')) {
    serverUrl = serverUrl.substring(0, serverUrl.length - 1);
  }
  final modelsUrl = Uri.parse('$serverUrl/models');
  final constantsServerUrl = args[0];

  try {
    print(modelsUrl);
    final headers = <String, String>{'appid': targetAppId};
    if (authToken != null) headers['Authorization'] = authToken;

    final response = await http.get(
      modelsUrl,
      headers: headers,
    );
    if (response.statusCode != 200) {
      print('Error fetching data from $modelsUrl: ${response.statusCode}');
      print('Response body: ${response.body}');
      exit(1);
    }

    final List<dynamic> allModels = jsonDecode(response.body);
    final List<dynamic> appModels = allModels
        .where((m) => m['app_id'] == targetAppId && m['version'] is int)
        .toList();
    if (appModels.isEmpty) {
      print('Error: No valid models found for app_id "$targetAppId".');
      exit(1);
    }

    appModels.sort(
      (a, b) => (a['version'] as int).compareTo(b['version'] as int),
    );
    final latestModel = appModels.last;
    final int latestVersion = latestModel['version'];

    final List<dynamic> latestClientCreateDdls =
        latestModel['client_create'] is List
        ? List<dynamic>.from(latestModel['client_create'])
        : [];
    if (latestClientCreateDdls.isEmpty) {
      print(
        'Error: client_create is null or empty for the latest version ($latestVersion) of app_id "$targetAppId".',
      );
      exit(1);
    }

    final modelDefaults = latestModel['model_with_client_defaults'];
    if (modelDefaults == null || modelDefaults is! Map<String, dynamic>) {
      print(
        'Error: "model_with_client_defaults" is missing or invalid in the latest version ($latestVersion) for app_id "$targetAppId".',
      );
      exit(1);
    }

    final List<dynamic> entities = modelDefaults['entities'] is List
        ? List<dynamic>.from(modelDefaults['entities'])
        : [];
    final List<dynamic> syncableEntities = entities
        .whereType<Map<String, dynamic>>()
        .where((entity) => entity['is_syncable'] == true)
        .toList();

    final buffer = StringBuffer();

    buffer.writeln("import 'package:sqlite_async/sqlite_async.dart';");
    buffer.writeln(
      "import 'package:sistemium_sync_flutter/sync_abstract.dart';",
    );
    buffer.writeln();

    buffer.writeln('class SyncConstants extends AbstractSyncConstants {');
    buffer.writeln("  @override");
    buffer.writeln("  final String appId = '$targetAppId';");
    buffer.writeln('}');
    buffer.writeln();

    buffer.writeln(
      'class PregeneratedMigrations extends AbstractPregeneratedMigrations {',
    );
    buffer.writeln('  @override');
    buffer.writeln('  final SqliteMigrations migrations = SqliteMigrations()');
    var needsAddColumnIfMissing = false;
    for (final modelData in appModels) {
      final int currentVersion = modelData['version'];
      final List<dynamic> clientMigrationDdls =
          modelData['client_migration'] is List
          ? List<dynamic>.from(modelData['client_migration'])
          : [];
      buffer.writeln('    ..add(SqliteMigration(');
      buffer.writeln('      $currentVersion,');
      buffer.writeln('      (tx) async {');
      final addsColumn = generateSqlExecutionCode(
        clientMigrationDdls,
        buffer,
        8,
        "client_migration",
        currentVersion,
      );
      if (addsColumn) needsAddColumnIfMissing = true;
      buffer.writeln('      },');
      buffer.writeln('    ))');
    }
    buffer.writeln('    ..createDatabase = SqliteMigration(');
    buffer.writeln('      $latestVersion,');
    buffer.writeln('      (tx) async {');
    final createAddsColumn = generateSqlExecutionCode(
      latestClientCreateDdls,
      buffer,
      8,
      "client_create",
      latestVersion,
    );
    if (createAddsColumn) needsAddColumnIfMissing = true;
    buffer.writeln('      },');
    buffer.writeln('    );');
    buffer.writeln('}');
    buffer.writeln();

    buffer.writeln('class MetaEntity extends AbstractMetaEntity {');
    buffer.writeln('  @override');
    buffer.writeln('  final Map<String, String> syncableColumnsString = {');
    for (final entityData in syncableEntities) {
      if (entityData is! Map<String, dynamic>) continue;
      final tableName = entityData['name'] as String?;
      final fields = entityData['fields'] is List
          ? List<dynamic>.from(entityData['fields'])
          : [];
      if (tableName == null || tableName.isEmpty || fields.isEmpty) continue;

      final columnNames = fields
          .map((f) => f is Map<String, dynamic> ? f['name'] as String? : null)
          .where(
            (name) => name != null && name.isNotEmpty && name != 'is_unsynced',
          )
          .toList();
      buffer.writeln("    '$tableName': '${columnNames.join(', ')}',");
    }
    buffer.writeln('  };');
    buffer.writeln('  @override');
    buffer.writeln('  final Map<String, List> syncableColumnsList = {');
    for (final entityData in syncableEntities) {
      if (entityData is! Map<String, dynamic>) continue;
      final tableName = entityData['name'] as String?;
      final fields = entityData['fields'] is List
          ? List<dynamic>.from(entityData['fields'])
          : [];
      if (tableName == null || tableName.isEmpty || fields.isEmpty) continue;

      final columnNames = fields
          .map((f) => f is Map<String, dynamic> ? f['name'] as String? : null)
          .where(
            (name) => name != null && name.isNotEmpty && name != 'is_unsynced',
          )
          .toList();
      buffer.writeln("    '$tableName': ${jsonEncode(columnNames)},");
    }
    buffer.writeln('  };');
    buffer.writeln('}');
    buffer.writeln();

    if (needsAddColumnIfMissing) buffer.write(addColumnIfMissingSource);

    final outputFile = File(outputFilePath);
    await outputFile.writeAsString(buffer.toString());
    print('Successfully generated $outputFilePath');
  } catch (e, s) {
    print('An error occurred: $e');
    print('Stack trace:\n$s');
    exit(1);
  }
}

/// The statement the server writes for a field that is new in a model version
/// (sistemium_sync_service, model_setup.ts): one table, one column, nothing
/// else. Only names that need no escaping in a Dart string are taken.
final _addColumnStatement = RegExp(
  r'^ALTER TABLE "([A-Za-z0-9_]+)" ADD COLUMN "([A-Za-z0-9_]+)" [^;]+;$',
);

/// What a generated file gets, once, when one of its steps adds a column.
///
/// A field that leaves the model keeps its column on every device that had
/// it: no step ever drops a column. The server compares a model version only
/// with the one before it, so when a field of that name comes back it writes
/// ADD COLUMN again. On those devices the statement fails ("duplicate column
/// name"), the whole migration is rolled back and the database no longer
/// opens. Only the device knows what its table holds, so the check is made
/// there: a step adds a column only when the table does not have it.
///
/// It is written into the generated file, not kept in this package's lib/:
/// a generated file then works with whichever version of the package the app
/// pins.
const addColumnIfMissingSource = r'''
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
''';

/// Writes the statements of one step, or of the create script, into [buffer].
/// Returns whether one of them is written as `_addColumnIfMissing`, so the
/// file needs [addColumnIfMissingSource].
bool generateSqlExecutionCode(
  List<dynamic> ddlObjects,
  StringBuffer buffer,
  int indentLevel,
  String context,
  int version,
) {
  final indent = ' ' * indentLevel;
  var addsColumn = false;
  if (ddlObjects.isEmpty) return addsColumn;
  for (final ddlObject in ddlObjects) {
    if (ddlObject is! Map<String, dynamic>) {
      print(
        'Warning: Invalid DDL object format in $context for version $version: $ddlObject',
      );
      continue;
    }
    final type = ddlObject['type'] as String?;
    final sql = ddlObject['sql'] as String?;
    if (sql == null || sql.trim().isEmpty) {
      if (ddlObjects.length == 1) continue;
      print(
        'Warning: Missing or empty SQL for DDL object in $context for version $version: $ddlObject',
      );
      continue;
    }
    final escapedSql = escapeSqlString(sql.trim());
    final addColumn = type == 'execute'
        ? _addColumnStatement.firstMatch(sql.trim())
        : null;
    if (addColumn != null) {
      buffer.writeln(
        "${indent}await _addColumnIfMissing(tx, '${addColumn[1]}', '${addColumn[2]}', r'''$escapedSql''');",
      );
      addsColumn = true;
    } else if (type == 'execute') {
      buffer.writeln("${indent}await tx.execute(r'''$escapedSql''');");
    } else if (type == 'batch') {
      final params = ddlObject['params'];
      if (params is List && params.isNotEmpty) {
        final paramsLiteral = jsonEncode(params);
        buffer.writeln(
          "${indent}await tx.executeBatch(r'''$escapedSql''', $paramsLiteral);",
        );
      } else {
        print(
          'Warning: Missing, invalid, or empty "params" for batch operation in $context for version $version: $ddlObject. Falling back to tx.execute.',
        );
        buffer.writeln("${indent}await tx.execute(r'''$escapedSql''');");
      }
    } else {
      print(
        'Warning: Unknown DDL type "$type" in $context for version $version: $ddlObject. Defaulting to tx.execute.',
      );
      buffer.writeln("${indent}await tx.execute(r'''$escapedSql''');");
    }
  }
  return addsColumn;
}

String escapeSqlString(String sql) => sql.replaceAll("'''", "'''\"'\"'\"'''");
