import 'package:flutter_test/flutter_test.dart';
import 'package:objectid/objectid.dart';

import 'support/phone.dart';

/// Rows changed on the phone and not yet sent, at the two moments the server's
/// rows of their table arrive: the answer to a read of the table, and the table
/// downloaded again because a RulesBoard row said so.
///
/// The answer to a read is left unapplied while a row of the table waits to be
/// sent (it could overwrite the row), and the table is synced again. The sync
/// that follows has to run whoever started the first one: until 2.11.1 it was
/// asked for from inside the answer's write transaction, and when the queue was
/// at rest (an app had called syncTable itself) it failed with a LockError and
/// was dropped.
///
/// A table downloaded again is replaced by what was downloaded. Until 2.11.1 a
/// table with a row waiting to be sent was left out of that "to resume", and
/// nothing resumed it: the download was thrown away, the table kept the rows the
/// server no longer has and never got those only a whole download brings. On a
/// phone the job runs in the queue, so a row written while it downloads still
/// waits when the tables are replaced.

void main() {
  final device = TestPhone('unsent_rows_test');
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

  Future<Map<Object?, Map<String, Object?>>> things() => device.rowsOf('Thing');

  Map<String, Object?> madeHere(String id, String name) => {'_id': id, 'id': 'thing-$id', 'name': name};

  final hasNoShadows = isNot(anyOf(contains('Thing_shadow'), contains('syncing_table_shadow')));

  onAPhone('a row made while its table is read is sent by the sync that follows, with nothing else syncing', () async {
    final theirs = server.thing();
    server.has('Thing', [theirs]);
    final mine = ObjectId().hexString;

    // The server is down for the send the write itself starts, and back after it.
    server.takesPosts = false;
    server.whileFetching('Thing', () async {
      await phone.write(tableName: 'Thing', data: madeHere(mine, 'made here'));
      await idle();
      server.takesPosts = true;
    });

    // As an app calls it, outside the queue: nothing else is syncing.
    await phone.syncTable('Thing');
    await idle();

    final rows = await things();
    expect(rows.keys, unorderedEquals([theirs['_id'], mine]));
    expect(rows[mine], containsPair('is_unsynced', 0));
    expect(server.rowOf('Thing', mine), containsPair('name', 'made here'));
  });

  group('a table downloaded again', () {
    late Map<String, Object?> onlyAWholeDownloadBrings;
    late Map<String, Object?> goneFromTheServer;
    late Map<String, Object?> onBoth;

    /// The phone has two rows. The server then drops one of them and tells nobody,
    /// and has one more whose ts is behind where the phone's reading stands: a
    /// read from there brings neither change.
    Future<void> thePhoneIsBehind() async {
      onlyAWholeDownloadBrings = server.thing(name: 'B');
      goneFromTheServer = server.thing(name: 'C');
      onBoth = server.thing(name: 'A');
      await device.pulled('Thing', [goneFromTheServer, onBoth]);
      server.hasNoLonger('Thing', goneFromTheServer['_id']);
      server.has('Thing', [onlyAWholeDownloadBrings]);
      await phone.syncTable('Thing');
      expect((await things()).keys, unorderedEquals([goneFromTheServer['_id'], onBoth['_id']]));
    }

    Future<void> theTableIsDownloadedAgain() => device.pulled('RulesBoard', [server.downloadAgain(['Thing'])]);

    onAPhone('is replaced by what the server has', () async {
      await thePhoneIsBehind();
      // And a row the phone has not read yet.
      final newest = server.thing(name: 'N');
      server.has('Thing', [newest]);

      await theTableIsDownloadedAgain();
      await idle();

      final rows = await things();
      expect(rows.keys, unorderedEquals([onBoth['_id'], onlyAWholeDownloadBrings['_id'], newest['_id']]));
      expect(await device.tables(), hasNoShadows);
      expect(await device.cursorOf('Thing'), newest['ts']);
      expect(await device.rowsOf('RulesBoard'), isEmpty);
    });

    onAPhone('keeps the rows waiting to be sent, and is replaced around them', () async {
      await thePhoneIsBehind();
      final made = ObjectId().hexString;

      // While it downloads, a row is made and one is changed, and the server is slow to take them.
      server.holdPosts();
      server.whileFetching(
        'Thing',
        () => phone.writeTransaction(
          affectedTables: ['Thing'],
          callback: (tx) async {
            await phone.write(tableName: 'Thing', data: madeHere(made, 'U'), tx: tx);
            await phone.write(tableName: 'Thing', data: {'_id': onBoth['_id'], 'name': 'A, changed here'}, tx: tx);
          },
        ),
      );

      await theTableIsDownloadedAgain();

      final expected = [onBoth['_id'], onlyAWholeDownloadBrings['_id'], made];
      var rows = await things();
      expect(rows.keys, unorderedEquals(expected));
      expect(rows[made], allOf(containsPair('name', 'U'), containsPair('is_unsynced', 1)));
      expect(rows[onBoth['_id']], allOf(containsPair('name', 'A, changed here'), containsPair('is_unsynced', 1)));
      expect(rows[onlyAWholeDownloadBrings['_id']], containsPair('name', 'B'));
      expect(await device.tables(), hasNoShadows);

      // The server takes them.
      server.answerPosts();
      await idle();

      rows = await things();
      expect(rows.keys, unorderedEquals(expected));
      expect(rows[made], allOf(containsPair('name', 'U'), containsPair('is_unsynced', 0)));
      expect(rows[onBoth['_id']], allOf(containsPair('name', 'A, changed here'), containsPair('is_unsynced', 0)));
      final madeOnTheServer = server.rowOf('Thing', made)!;
      final changedOnTheServer = server.rowOf('Thing', onBoth['_id'])!;
      expect(madeOnTheServer, containsPair('name', 'U'));
      expect(changedOnTheServer, containsPair('name', 'A, changed here'));
      // Each is the version the server stored, and the phone has read up to the newer of the two.
      expect(rows[made], containsPair('ts', madeOnTheServer['ts']));
      expect(rows[onBoth['_id']], containsPair('ts', changedOnTheServer['ts']));
      final stored = [madeOnTheServer['ts'] as String, changedOnTheServer['ts'] as String]..sort();
      expect(await device.cursorOf('Thing'), stored.last);
    });

    onAPhone('leaves a row changed here and on the server as the server has it, as any refused send does', () async {
      await thePhoneIsBehind();
      // The row changes on the server, which the phone has not read yet, and then on the phone.
      final theirs = {...onBoth, 'name': 'A, changed on the server', 'ts': server.nextTs()};
      server.has('Thing', [theirs]);
      server.holdPosts();
      server.whileFetching(
        'Thing',
        () => phone.write(tableName: 'Thing', data: {'_id': onBoth['_id'], 'name': 'A, changed here'}),
      );

      await theTableIsDownloadedAgain();

      // It waits to be sent, so the download did not replace it.
      expect((await things())[onBoth['_id']], allOf(containsPair('name', 'A, changed here'), containsPair('is_unsynced', 1)));

      // The server refuses a change made on the older version. The read that follows
      // starts where the table stood before the download, and so brings the server's row.
      server.answerPosts();
      await idle();

      expect(server.rowOf('Thing', onBoth['_id']), containsPair('name', 'A, changed on the server'));
      expect(
        (await things())[onBoth['_id']],
        allOf(containsPair('name', 'A, changed on the server'), containsPair('ts', theirs['ts']), containsPair('is_unsynced', 0)),
      );
      expect(await device.cursorOf('Thing'), theirs['ts']);
    });

    test('keeps them when it is the queue that downloads it, as on a phone', () {
      device.server.opensLiveStream = true;
      return device.signedIn(() async {
        await device.connected();
        await thePhoneIsBehind();
        final made = ObjectId().hexString;

        // While it downloads a row is made. The send the write asks for waits in the queue,
        // behind the download, with the server taking everything at once.
        server.whileFetching('Thing', () => phone.write(tableName: 'Thing', data: madeHere(made, 'U')));

        final readsOfTheBoard = server.readsOf('RulesBoard');
        server.has('RulesBoard', [server.downloadAgain(['Thing'])]);
        server.says('RulesBoard');
        await device.until(() => server.readsOf('RulesBoard') > readsOfTheBoard, 'the phone reading RulesBoard');
        await idle();

        final rows = await things();
        expect(rows.keys, unorderedEquals([onBoth['_id'], onlyAWholeDownloadBrings['_id'], made]));
        expect(rows[made], allOf(containsPair('name', 'U'), containsPair('is_unsynced', 0)));
        expect(server.rowOf('Thing', made), containsPair('name', 'U'));
        expect(await device.tables(), hasNoShadows);
        expect(await device.cursorOf('Thing'), server.rowOf('Thing', made)?['ts']);
      });
    });

    onAPhone('is replaced also while the server takes nothing, and the phone does not go on asking', () async {
      await thePhoneIsBehind();
      final made = ObjectId().hexString;

      // While it downloads a row is made; the send the write starts is refused, and so is every later one.
      server.takesPosts = false;
      server.whileFetching('Thing', () async {
        await phone.write(tableName: 'Thing', data: madeHere(made, 'U'));
        await idle();
      });

      await theTableIsDownloadedAgain();
      await idle();

      final rows = await things();
      expect(rows.keys, unorderedEquals([onBoth['_id'], onlyAWholeDownloadBrings['_id'], made]));
      expect(rows[made], allOf(containsPair('name', 'U'), containsPair('is_unsynced', 1)));
      expect(await device.tables(), hasNoShadows);
      expect(await device.rowsOf('RulesBoard'), isEmpty);

      // Two reads before the download and the download itself. The write's own send, and
      // the three tries of the sync that follows the download, which then gives up.
      expect(server.readsOf('Thing'), 3);
      expect(server.postsOf('Thing'), 4);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await idle();
      expect(server.readsOf('Thing'), 3);
      expect(server.postsOf('Thing'), 4);
      expect(server.readsOf('RulesBoard'), 1);
    });
  });
}
