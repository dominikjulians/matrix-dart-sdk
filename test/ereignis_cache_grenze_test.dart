// SPDX-FileCopyrightText: 2026 Dominik Julian Wittkowski
//
// SPDX-License-Identifier: AGPL-3.0-or-later

// Zwischenspeicher der Ereignis-Box mit Obergrenze (Fork 22.12.2026).
//
// Anlass: Der Rechner-Client belegte nach gut 40 Stunden 5,6 GB. Gemessen
// (Dart-Heap nach erzwungener Speicherbereinigung): Die Box hielt jedes je
// gelesene oder geschriebene Ereignis im Arbeitsspeicher, rund 2 Byte je
// Zeichen JSON — auch nachdem `deleteTimelineForRoom` die Zeitleiste
// verworfen hatte, soweit es mehr als `loeschenHoechstens` Ereignisse waren
// (den Rest räumt die App per SQL an der Box vorbei).
//
// Geprüft wird das Verhalten, nicht der Heap: Ein Ereignis, dessen Zeile per
// SQL gelöscht ist, darf nur dann noch geliefert werden, wenn es innerhalb der
// Grenze im Zwischenspeicher steht.
@TestOn('vm')
library;

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

import 'package:matrix/matrix.dart';

const _raumId = '!raum:test.invalid';

Future<(Database, MatrixSdkDatabase, Client, Room)> _umgebung() async {
  final roh = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final sdk = await MatrixSdkDatabase.init(
    'cache',
    database: roh,
    sqfliteFactory: databaseFactoryFfi,
  );
  final client = Client('cache', database: sdk);
  return (roh, sdk, client, Room(id: _raumId, client: client));
}

/// Ereignis mit rund [zeichen] Zeichen JSON.
Future<void> _ereignis(
  MatrixSdkDatabase sdk,
  Client client,
  String id, {
  int zeichen = 10000,
}) => sdk.storeEventUpdate(
  _raumId,
  MatrixEvent(
    type: EventTypes.Message,
    content: {'msgtype': 'm.text', 'body': id, 'fuell': 'x' * zeichen},
    senderId: '@agent:test.invalid',
    eventId: id,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1790000000000),
  ),
  EventUpdateType.timeline,
  client,
);

Future<void> _zeilenLoeschen(MatrixSdkDatabase sdk) =>
    sdk.mitVerbindungExklusiv((db) async => db.delete('box_events'));

void main() {
  setUpAll(sqfliteFfiInit);

  final vorgabe = MatrixSdkDatabase.ereignisCacheGrenze;
  tearDown(() => MatrixSdkDatabase.ereignisCacheGrenze = vorgabe);

  test('Vorgabe: 8 Millionen Zeichen', () {
    expect(MatrixSdkDatabase.ereignisCacheGrenze, 8 * 1024 * 1024);
  });

  test('gespeicherte Ereignisse bleiben nicht unbegrenzt im Arbeitsspeicher', () async {
    MatrixSdkDatabase.ereignisCacheGrenze = 200000;
    final (_, sdk, client, raum) = await _umgebung();
    for (var i = 0; i < 100; i++) {
      await _ereignis(sdk, client, '\$e$i');
    }
    // 100 Ereignisse zu je rund 10 000 Zeichen, Grenze 200 000.
    expect(sdk.ereignisCacheZeichen, lessThanOrEqualTo(200000));
    expect(sdk.ereignisCacheEintraege, lessThan(25));
    // Aus der Datenbank kommen weiter alle.
    expect((await sdk.getEventById('\$e0', raum))?.eventId, '\$e0');
    expect(await sdk.getEventList(raum), hasLength(100));

    // Zeilen per SQL gelöscht (wie die Datenbank-Wache der App die Waisen
    // räumt): Was nicht mehr im Zwischenspeicher steht, gibt es nicht mehr.
    await _ereignis(sdk, client, '\$zuletzt');
    await _zeilenLoeschen(sdk);
    expect(await sdk.getEventById('\$e1', raum), isNull);
    expect((await sdk.getEventById('\$zuletzt', raum))?.eventId, '\$zuletzt');
    await client.dispose(closeDatabase: true);
  });

  test('ein Sync-Durchlauf (eine Transaktion) über der Grenze bleibt in sich '
      'lesbar', () async {
    MatrixSdkDatabase.ereignisCacheGrenze = 50000;
    final (_, sdk, client, raum) = await _umgebung();
    await sdk.transaction(() async {
      for (var i = 0; i < 40; i++) {
        await _ereignis(sdk, client, '\$t$i');
      }
      // Noch nicht in der Datenbank — kommt aus dem Zwischenspeicher.
      for (var i = 0; i < 40; i++) {
        expect(
          (await sdk.getEventById('\$t$i', raum))?.eventId,
          '\$t$i',
          reason: 'Ereignis $i',
        );
      }
    });
    expect(sdk.ereignisCacheZeichen, lessThanOrEqualTo(50000));
    expect(await sdk.getEventList(raum), hasLength(40));
    await client.dispose(closeDatabase: true);
  });

  test('verworfene Zeitleiste: nichts bleibt als Platzhalter stehen', () async {
    final (_, sdk, client, raum) = await _umgebung();
    for (var i = 0; i < 30; i++) {
      await _ereignis(sdk, client, '\$v$i', zeichen: 100);
    }
    expect(sdk.ereignisCacheEintraege, 30);
    await sdk.transaction(() => sdk.deleteTimelineForRoom(_raumId));
    expect(sdk.ereignisCacheEintraege, 0);
    expect(await sdk.getEventById('\$v3', raum), isNull);
    await client.dispose(closeDatabase: true);
  });

  test('ohne Grenze wie bisher (Gegenprobe)', () async {
    MatrixSdkDatabase.ereignisCacheGrenze = null;
    final (_, sdk, client, raum) = await _umgebung();
    for (var i = 0; i < 100; i++) {
      await _ereignis(sdk, client, '\$e$i');
    }
    expect(sdk.ereignisCacheEintraege, 100);
    await _zeilenLoeschen(sdk);
    expect((await sdk.getEventById('\$e1', raum))?.eventId, '\$e1');
    await client.dispose(closeDatabase: true);
  });
}
