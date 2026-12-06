import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:queue_system/core/database/queue_database.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/core/security/ticket_cipher.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/queue_api.dart';
import 'package:queue_system/features/queue/data/sqlite_queue_repository.dart';
import 'package:queue_system/features/queue/data/sync/queue_sync_service.dart';
import 'package:queue_system/features/queue/domain/entities/enums.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers.dart';

void main() {
  group('TicketCipher', () {
    test('encrypts, decrypts, and finds the same id again', () {
      final stored = cipher.encryptId('local-123');
      expect(stored, isNot(contains('local-123')));
      expect(cipher.decryptId(stored), 'local-123');
      expect(cipher.encryptId('local-123'), stored);
      expect(cipher.encryptId('local-124'), isNot(stored));
    });

    test('rejects changed text, another phone\'s key, and plain text', () {
      final stored = cipher.encryptId('local-123');
      final other = TicketCipher(Uint8List.fromList(List.filled(32, 8)));
      expect(other.decryptId(stored), isNull);
      expect(cipher.decryptId('local-123'), isNull);
      for (var i = TicketCipher.prefix.length; i < stored.length; i++) {
        final c = stored[i] == 'A' ? 'B' : 'A';
        final changed = stored.replaceRange(i, i + 1, c);
        // The last characters may hold unused bits; only bytes matter.
        if (base64Url
                .decode(stored.substring(TicketCipher.prefix.length))
                .toString() ==
            _tryDecode(changed)) {
          continue;
        }
        expect(cipher.decryptId(changed), isNull, reason: 'character $i');
      }
      expect(cipher.decryptId(TicketCipher.prefix), isNull);
      expect(cipher.decryptId('${TicketCipher.prefix}AAAA'), isNull);
    });
  });

  group('stored tickets', () {
    late MockQueueServer server;
    late Database db;
    late SqliteQueueRepository repo;
    late QueueSyncService sync;
    late String id;
    late int? number;

    setUp(() async {
      server = await MockQueueServer.start(random: Random(1), ticketCount: 300);
      (db, repo) = await openRepo();
      final client = ApiClient(baseUrl: server.baseUrl);
      sync = QueueSyncService(
        repository: repo,
        api: QueueApi(client),
        interval: const Duration(hours: 1),
      );
      addTearDown(() async {
        sync.dispose();
        client.close();
        await repo.dispose();
        await db.close();
        await server.close();
      });
      await sync.syncNow();
      id = (await repo.requestTicketOffline(
        officeId: 'main',
        serviceCode: 'A',
        now: DateTime.now(),
      )).id;
      await sync.syncNow();
      number = (await repo.getTicket(id))!.number;
      expect(number, isNotNull);
    });

    test('the id is not readable in the database', () async {
      final dump = jsonEncode([
        await db.query('tickets'),
        await db.query('sync_meta'),
      ]);
      expect(dump, isNot(contains(id)));
      expect(await repo.checkTickets(now: DateTime.now()), 0);
    });

    for (final (what, change) in [
      ('a better number', {'number': 1000}),
      ('a called status', {'status': 'called', 'counter': 1}),
      ('a different owner', {'is_mine': 0}),
      ('a removed seal', {'seal': null}),
    ]) {
      test('$what is undone by the server', () async {
        await db.update('tickets', change, where: 'is_mine = 1');
        expect(await repo.checkTickets(now: DateTime.now()), 1);
        // Not trusted until the server has confirmed it.
        final doubted = (await repo.getTicket(id))!;
        expect(doubted.syncState, SyncState.pendingCreate);
        expect(doubted.number, isNull);

        await sync.syncNow();
        final t = (await repo.getTicket(id))!;
        expect(t.number, number);
        expect(t.status, TicketStatus.waiting);
        expect(t.isMine, isTrue);
        expect(t.syncState, SyncState.synced);
      });
    }

    test('someone else\'s ticket can\'t be claimed', () async {
      final theirs = (await db.query(
        'tickets',
        where: "is_mine = 0 AND office_id = 'north' AND status = 'waiting'",
        limit: 1,
      )).single['id'];
      await db.update(
        'tickets',
        {'is_mine': 1},
        where: 'id = ?',
        whereArgs: [theirs],
      );
      await repo.checkTickets(now: DateTime.now());
      expect((await repo.getMyTickets()).map((t) => t.id), [id]);
    });

    test('an edited place in line is put right by the next sync', () async {
      final before = (await repo.getMyPosition(id))!.position;
      await db.update('tickets', {'position': 1}, where: 'is_mine = 1');
      await sync.syncNow();
      expect((await repo.getMyPosition(id))!.position, before);
    });
  });

  test('upgrading encrypts tickets already on the phone', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('queue_security');
    addTearDown(() => dir.delete(recursive: true));
    final path = p.join(dir.path, 'queue.db');
    final old = await QueueDatabase.open(
      databaseFactoryFfi,
      path,
      atVersion: 2,
    );
    final oldRepo = SqliteQueueRepository(old);
    await oldRepo.saveOfficeStatuses([office('main')]);
    final t = await oldRepo.requestTicketOffline(
      officeId: 'main',
      serviceCode: 'A',
      now: now,
    );
    await oldRepo.takeChangesToSend();
    await old.close();
    expect(latin1.decode(await File(path).readAsBytes()), contains(t.id));

    final db = await QueueDatabase.open(
      databaseFactoryFfi,
      path,
      encryptTickets: (db) => SqliteQueueRepository.encryptTickets(db, cipher),
    );
    final repo = SqliteQueueRepository(db, cipher: cipher);
    expect(await repo.checkTickets(now: now), 0);
    expect((await repo.getMyTickets()).single.id, t.id);
    await db.close();
    // Not even in the file's unused space.
    expect(
      latin1.decode(await File(path).readAsBytes()),
      isNot(contains(t.id)),
    );
  });
}

String? _tryDecode(String stored) {
  try {
    return base64Url
        .decode(stored.substring(TicketCipher.prefix.length))
        .toString();
  } on FormatException {
    return null;
  }
}
