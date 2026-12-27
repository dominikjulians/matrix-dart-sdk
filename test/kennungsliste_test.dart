// SPDX-FileCopyrightText: 2026 Dominik Julian Wittkowski
//
// SPDX-License-Identifier: AGPL-3.0-or-later

// Fork 27.12.2026 (Dauerlast): Die Kennungsliste eines Raums wird in der
// Datenbank ergänzt statt ganz neu geschrieben. An ihr hängt der Verlauf.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

import 'package:matrix/matrix.dart';
import 'package:matrix/src/database/sqflite_box.dart';

void main() {
  late Directory ordner;
  late String datei;

  setUp(() {
    ordner = Directory.systemTemp.createTempSync('kennungsliste');
    datei = '${ordner.path}/a.sqlite';
  });

  Future<Database> oeffnen() => databaseFactoryFfi.openDatabase(
    datei,
    options: OpenDatabaseOptions(singleInstance: false),
  );

  Future<String?> roh(Database db, String tabelle, String key) async {
    final z = await db.query(tabelle, where: 'k = ?', whereArgs: [key]);
    return z.isEmpty ? null : z.single['v'] as String?;
  }

  MatrixEvent ereignis(String id) => MatrixEvent.fromJson({
    'type': 'm.room.message',
    'origin_server_ts': 1,
    'content': {'body': id},
    'event_id': id,
    'sender': '@a:x',
  });

  Future<(MatrixSdkDatabase, Database)> sdk() async {
    final db = await oeffnen();
    final m = await MatrixSdkDatabase.init(
      'probe',
      database: db,
      sqfliteFactory: databaseFactoryFfi,
    );
    return (m, db);
  }

  group('Box.listeAnfuegen', () {
    // Umlaut, Anführungszeichen, Schrägstrich: Kennungen kommen vom Server.
    const seltsam = [r'$ä"b\c', r"$it's", r'$😀', r'$a,b]['];

    for (final hinten in [false, true]) {
      for (final gesammelt in [false, true]) {
        test('Zeichen für Zeichen wie put '
            '(hinten: $hinten, Transaktion: $gesammelt)', () async {
          final db = await oeffnen();
          final c = await BoxCollection.open('t', {'l'}, sqfliteDatabase: db);
          final box = c.openBox<List>('l');
          var ids = <String>[];
          Future<void> lauf() async {
            for (final id in [r'$1', r'$2', ...seltsam, r'$3']) {
              ids = List<String>.from(await box.get('neu') ?? []);
              ids.insert(hinten ? ids.length : 0, id);
              await box.listeAnfuegen('neu', ids, id, hinten: hinten);
            }
            await box.put('ganz', ids);
          }

          await (gesammelt ? c.transaction(lauf) : lauf());

          expect(await roh(db, 'l', 'neu'), await roh(db, 'l', 'ganz'));
          expect(ids.length, 7);
          box.clearQuickAccessCache();
          expect(await box.get('neu'), ids);
          await c.close();
        });
      }
    }

    test('fehlt die Zeile, wird die ganze Liste geschrieben', () async {
      final db = await oeffnen();
      final c = await BoxCollection.open('t', {'l'}, sqfliteDatabase: db);
      final box = c.openBox<List>('l');
      await box.listeAnfuegen('r', ['b', 'a'], 'b');
      expect(await roh(db, 'l', 'r'), '["b","a"]');
      await c.close();
    });
  });

  test('Verlauf: neu vorn, älter hinten, nichts doppelt, nach Neustart '
      'gleich', () async {
    var (m, db) = await sdk();
    var client = Client('probe', database: m);
    Future<void> neu(String id, EventUpdateType t) =>
        m.storeEventUpdate('!r:x', ereignis(id), t, client);

    await m.transaction(() async {
      await neu(r'$3', EventUpdateType.timeline);
      await neu(r'$4', EventUpdateType.timeline);
      await neu(r'$2', EventUpdateType.history);
      await neu(r'$4', EventUpdateType.timeline);
    });
    await neu(r'$1', EventUpdateType.history);
    await neu(r'$5', EventUpdateType.timeline);
    await neu(r'$2', EventUpdateType.history);
    await m.removeEvent(r'$3', '!r:x');
    await neu(r'$6', EventUpdateType.timeline);
    const soll = [r'$6', r'$5', r'$4', r'$2', r'$1'];

    Future<List<String>> verlauf() async => (await m.getEventList(
      Room(id: '!r:x', client: client),
    )).map((e) => e.eventId).toList();
    expect(await verlauf(), soll);
    await m.close();

    (m, db) = await sdk();
    client = Client('probe', database: m);
    expect(await verlauf(), soll);
    expect(
      await roh(db, 'box_timeline_fragments', TupleKey('!r:x', '').toString()),
      jsonEncode(soll),
    );
    await m.close();
  });

  test(
    'Lücke beim Nachladen: Nach dem Verwerfen beginnt die Liste neu',
    () async {
      final (m, _) = await sdk();
      final client = Client('probe', database: m);
      final raum = Room(id: '!r:x', client: client);
      await m.transaction(() async {
        await m.storeEventUpdate(
          raum.id,
          ereignis(r'$alt1'),
          EventUpdateType.timeline,
          client,
        );
        await m.storeEventUpdate(
          raum.id,
          ereignis(r'$alt2'),
          EventUpdateType.timeline,
          client,
        );
      });
      // So behandelt der Client `limited: true`: verwerfen, dann neu füllen.
      await m.transaction(() async {
        await m.deleteTimelineForRoom(raum.id);
        for (final id in [r'$neu1', r'$neu2']) {
          await m.storeEventUpdate(
            raum.id,
            ereignis(id),
            EventUpdateType.timeline,
            client,
          );
        }
      });
      expect((await m.getEventList(raum)).map((e) => e.eventId), [
        r'$neu2',
        r'$neu1',
      ]);
      expect(await m.getTimelineEventCount(raum.id), 2);
      await m.close();
    },
  );

  test('hart beendet mitten im Schreiben: nichts fehlt, nichts doppelt, '
      'Reihenfolge stimmt', () async {
    var ab = 0;
    for (final ms in [40, 90, 150, 230, 310]) {
      final p = await Process.start(Platform.resolvedExecutable, [
        'test/hilfen/kennungsliste_schreiber.dart',
        datei,
        '$ab',
      ]);
      final fehler = p.stderr.transform(utf8.decoder).join();
      var letzte = ab - 1;
      final erste = Completer<void>();
      final zeilen = p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((z) {
            letzte = int.tryParse(z) ?? letzte;
            if (!erste.isCompleted) erste.complete();
          });
      await erste.future.timeout(const Duration(seconds: 60));
      await Future.delayed(Duration(milliseconds: ms));
      p.kill(ProcessSignal.sigkill);
      await p.exitCode;
      await zeilen.asFuture<void>().timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );

      final (m, db) = await sdk();
      final liste = List<String>.from(
        jsonDecode(
          (await roh(
            db,
            'box_timeline_fragments',
            TupleKey('!r:x', '').toString(),
          ))!,
        ),
      );
      final n = liste.length;
      expect(n.isEven, isTrue, reason: 'halbe Transaktion');
      expect(n ~/ 2, greaterThan(letzte), reason: await fehler);
      expect(liste, [for (var i = n - 1; i >= 0; i--) '\$e$i']);
      final zeilenZahl = await db.rawQuery('SELECT count(*) c FROM box_events');
      expect(zeilenZahl.single['c'], n);
      ab = n ~/ 2;
      await m.close();
    }
    expect(ab, greaterThan(20));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
