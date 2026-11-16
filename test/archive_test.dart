import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:objectid/objectid.dart';

import 'support/phone.dart';

/// A row deleted elsewhere leaves this device through Archive: the server sends
/// an Archive row, the sync deletes the row it names and clears the Archive row.
/// It finds the row by `_id`: `Archive.id` has to be the `_id` of the deleted
/// row, and no other id of it does anything. A row deleted on this device waits
/// in Archive, unsynced, until the server has it.
///
/// Held here on the library as an app drives it (support/phone.dart): its
/// database on disk, the sync of a table as an app calls it, and a server that
/// answers over HTTP with what the test gave it.

void main() {
  final device = TestPhone('archive_test');
  late SyncServer server;
  late BackendNotifier phone;

  setUp(() async {
    await device.start();
    server = device.server;
    phone = device.backend;
  });

  tearDown(device.stop);

  Future<void> idle() => device.idle();

  void onAPhone(String description, Future<void> Function() body) =>
      test(description, () => device.signedIn(body));

  Future<void> pulled(String table, List<Map<String, Object?>> rows) => device.pulled(table, rows);

  Future<List<Object?>> things() async => [
    for (final row in await phone.getAll('SELECT _id FROM "Thing"')) row['_id'],
  ];

  Future<List<Map<String, Object?>>> archive() async => [
    for (final row in await phone.getAll('SELECT * FROM "Archive"')) Map<String, Object?>.from(row),
  ];

  onAPhone('an Archive row that names a row by its _id removes that row and is cleared', () async {
    final gone = server.thing();
    final stays = server.thing();
    await pulled('Thing', [gone, stays]);
    expect(await things(), unorderedEquals([gone['_id'], stays['_id']]));

    final row = server.archiveOf(gone['_id']);
    await pulled('Archive', [row]);

    expect(await things(), [stays['_id']]);
    expect(await archive(), isEmpty);
    // It was taken, so it is not asked for again.
    final cursor = await phone.get("SELECT last_received_ts FROM syncing_table WHERE entity_name = 'Archive'");
    expect(cursor?['last_received_ts'], row['ts']);
  });

  onAPhone('an Archive row that names anything else removes nothing, and is cleared', () async {
    final one = server.thing();
    final other = server.thing();
    await pulled('Thing', [one, other]);

    await pulled('Archive', [
      // Another id of a row here: what a backend that knows the row by `id` writes.
      server.archiveOf(one['id']),
      // An _id no row here has.
      server.archiveOf(ObjectId().hexString),
      // The _id of a row here, in a table this app does not sync.
      server.archiveOf(other['_id'], name: 'Elsewhere'),
    ]);

    expect(await things(), unorderedEquals([one['_id'], other['_id']]));
    expect(await archive(), isEmpty);
  });

  onAPhone('an Archive row waiting to be sent is left alone while the others are applied', () async {
    final goneElsewhere = server.thing();
    final deletedHere = server.thing();
    final stays = server.thing();
    await pulled('Thing', [goneElsewhere, deletedHere, stays]);

    // An Archive row that arrived and was not applied: the app was closed between the two.
    final arrived = server.archiveOf(goneElsewhere['_id']);
    await phone.execute('INSERT INTO "Archive" (_id, ts, id, name) VALUES (?, ?, ?, ?)', [
      arrived['_id'],
      arrived['ts'],
      arrived['id'],
      arrived['name'],
    ]);

    // While Archive is being fetched the user deletes a row, and the server is slow to take it.
    server.holdPosts();
    server.whileFetching('Archive', () => phone.delete(tableName: 'Thing', id: deletedHere['_id'] as String));
    await phone.syncTable('Archive');

    Future<void> expectTheDeleteStillWaits() async {
      expect(await things(), [stays['_id']]);
      final waiting = await archive();
      expect(waiting, hasLength(1));
      expect(waiting.single, containsPair('id', deletedHere['_id']));
      expect(waiting.single, containsPair('name', 'Thing'));
      expect(waiting.single, containsPair('is_unsynced', 1));
      expect(jsonDecode(waiting.single['data'] as String), containsPair('_id', deletedHere['_id']));
    }

    // The row that arrived did its work and is gone; the delete made here waits to be sent.
    await expectTheDeleteStillWaits();

    // The server does not take it in the end, and it goes on waiting.
    server.takesPosts = false;
    server.answerPosts();
    await idle();
    expect(server.refusedPosts, contains('Archive'));
    await expectTheDeleteStillWaits();
  });
}
