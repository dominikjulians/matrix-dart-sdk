// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Agent-Ecosystem (03.12.2026, Sicherheitskorrektur): In einem Raum mit
// m.room.encryption geht nie ein unverschlüsselter Datei-Upload hinaus.
// Anlass und Regel: Room.dateiVerschluesselungErzwingen.

import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:matrix/matrix.dart';

import 'fake_client.dart';

void main() {
  group('Datei-Upload nie still unverschlüsselt', () {
    late Client client;

    Room raum(String id, {bool verschluesselt = false, bool partial = false}) {
      final r = Room(id: id, client: client)..partial = partial;
      if (verschluesselt) {
        r.setState(
          StrippedStateEvent(
            type: EventTypes.Encryption,
            content: {'algorithm': 'm.megolm.v1.aes-sha2'},
            senderId: '@test:fakeServer.notExisting',
            stateKey: '',
          ),
        );
      }
      return r;
    }

    bool hochgeladen() => FakeMatrixApi.calledEndpoints.keys.any(
      (k) => k.contains('/media/') && k.contains('upload'),
    );

    setUp(() async {
      client = await getClient();
      FakeMatrixApi.calledEndpoints.clear();
    });

    tearDown(() async {
      await client.dispose(closeDatabase: true);
    });

    test('unverschlüsselter Raum: keine Verschlüsselung verlangt', () async {
      final r = raum('!klar:fakeServer.notExisting');
      expect(await r.dateiVerschluesselungErzwingen(), isFalse);
    });

    test('Raumzustand noch nicht vollständig geladen: erst nachladen, dann '
        'entscheiden', () async {
      final r = raum('!halb:fakeServer.notExisting', partial: true);
      expect(await r.dateiVerschluesselungErzwingen(), isFalse);
      expect(r.partial, isFalse, reason: 'postLoad muss gelaufen sein');
    });

    test(
      'verschlüsselter Raum: verschlüsseln ODER abbrechen, nie Klartext',
      () async {
        final r = raum('!geheim:fakeServer.notExisting', verschluesselt: true);
        if (client.encryptionEnabled) {
          expect(await r.dateiVerschluesselungErzwingen(), isTrue);
        } else {
          await expectLater(
            r.dateiVerschluesselungErzwingen(),
            throwsA(isA<DateiVerschluesselungNichtBereit>()),
          );
        }
      },
    );

    test(
      'sendFileEvent: verschlüsselter Raum ohne bereite Verschlüsselung lädt '
      'nichts hoch',
      () async {
        if (client.encryptionEnabled) {
          markTestSkipped('Verschlüsselung in diesem Lauf verfügbar');
          return;
        }
        final r = raum('!geheim2:fakeServer.notExisting', verschluesselt: true);
        await expectLater(
          r.sendFileEvent(
            MatrixFile(bytes: Uint8List.fromList([1, 2, 3]), name: 'file.jpeg'),
            txid: 'txklar1',
          ),
          throwsA(isA<DateiVerschluesselungNichtBereit>()),
        );
        expect(hochgeladen(), isFalse);
      },
    );

    test(
      'sendFileEventStream: verschlüsselter Raum ohne bereite Verschlüsselung '
      'lädt nichts hoch',
      () async {
        if (client.encryptionEnabled) {
          markTestSkipped('Verschlüsselung in diesem Lauf verfügbar');
          return;
        }
        final r = raum('!geheim3:fakeServer.notExisting', verschluesselt: true);
        await expectLater(
          r.sendFileEventStream(
            name: 'file.jpeg',
            laenge: 3,
            oeffnen: () => Stream.value([1, 2, 3]),
            txid: 'txklar2',
          ),
          throwsA(isA<DateiVerschluesselungNichtBereit>()),
        );
        expect(hochgeladen(), isFalse);
      },
    );

    bool gesendet() =>
        FakeMatrixApi.calledEndpoints.keys.any((k) => k.contains('/send/'));

    test('L12 Textnachricht: verschlüsselter Raum ohne bereite Verschlüsselung '
        'sendet nichts, auch keinen Klartext', () async {
      if (client.encryptionEnabled) {
        markTestSkipped('Verschlüsselung in diesem Lauf verfügbar');
        return;
      }
      final r = raum('!geheim4:fakeServer.notExisting', verschluesselt: true);
      final id = await r.sendTextEvent('streng geheim', txid: 'txtext1');
      expect(id, isNull, reason: 'als fehlgeschlagen markiert, nicht gesendet');
      expect(gesendet(), isFalse);
      final reaktion = await r.sendReaction('\$ereignis', 'ok', txid: 'txr1');
      expect(reaktion, isNull);
      expect(gesendet(), isFalse);
    });

    test(
      'L12 Textnachricht: Raumzustand unvollständig wird erst nachgeladen',
      () async {
        final r = raum('!halb2:fakeServer.notExisting', partial: true);
        await r.sendTextEvent('hallo', txid: 'txtext2');
        expect(r.partial, isFalse, reason: 'postLoad muss gelaufen sein');
      },
    );

    test(
      'L12 Textnachricht: unverschlüsselter Raum sendet weiter normal',
      () async {
        final r = raum('!klar3:fakeServer.notExisting');
        await r.sendTextEvent('hallo', txid: 'txtext3');
        expect(gesendet(), isTrue);
      },
    );

    test(
      'unverschlüsselter Raum: sendFileEvent lädt weiter normal hoch',
      () async {
        final r = raum('!klar2:fakeServer.notExisting');
        await r.sendFileEvent(
          MatrixFile(bytes: Uint8List.fromList([1, 2, 3]), name: 'file.jpeg'),
          txid: 'txklar3',
        );
        expect(hochgeladen(), isTrue);
      },
    );
  });
}
