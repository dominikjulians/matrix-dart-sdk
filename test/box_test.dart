// SPDX-FileCopyrightText: 2019-Present Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'package:matrix/src/database/sqflite_box.dart'
    if (dart.library.js_interop) 'package:matrix/src/database/indexeddb_box.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

void main() {
  group('Box tests', () {
    late BoxCollection collection;
    const boxNames = <String>{'cats', 'dogs'};
    const data = {'name': 'Fluffy', 'age': 2};
    const data2 = {'name': 'Loki', 'age': 4};
    Database? db;
    const isWeb = bool.fromEnvironment('dart.library.js_interop');
    setUp(() async {
      if (!isWeb) {
        db = await databaseFactoryFfi.openDatabase(':memory:');
      }
      collection = await BoxCollection.open(
        'testbox',
        boxNames,
        sqfliteDatabase: db,
        sqfliteFactory: isWeb ? null : databaseFactoryFfi,
      );
    });

    test('Box.put and Box.get', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      expect(await box.get('fluffy'), data);
      await box.clear();
    });

    test('Box.getAll', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      expect(await box.getAll(['fluffy', 'loki']), [data, data2]);
      await box.clear();
    });

    test('Box.getAllKeys', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      expect(await box.getAllKeys(), ['fluffy', 'loki']);
      await box.clear();
    });

    test('Box.getAllValues', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      expect(await box.getAllValues(), {'fluffy': data, 'loki': data2});
      await box.clear();
    });

    test('Box.delete', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      await box.delete('fluffy');
      expect(await box.get('fluffy'), null);
      await box.clear();
    });

    test('Box.delete in transaction', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      await collection.transaction(() async {
        await box.delete('fluffy');
        expect(await box.get('fluffy'), null);
      });
      expect(await box.get('fluffy'), null);
      await box.clear();
    });

    test('Box.deleteAll', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      await box.deleteAll(['fluffy', 'loki']);
      expect(await box.get('fluffy'), null);
      expect(await box.get('loki'), null);
      await box.clear();
    });

    test('Box.clear', () async {
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await box.put('loki', data2);
      await box.clear();
      expect(await box.get('fluffy'), null);
      expect(await box.get('loki'), null);
    });

    // 22.12.2026 (Agent Ecosystem, Speicher): Der Zwischenspeicher einer Box
    // hielt jeden je gelesenen oder geschriebenen Wert bis zum Prozessende.
    group('cacheGrenzeZeichen', () {
      final gross = {'text': 'x' * 1000};

      // Die Tests oben teilen sich dieselbe Datenbank im Speicher.
      setUp(() async => db?.delete('cats'));

      Future<void> zeileLoeschen(String key) =>
          db!.delete('cats', where: 'k = ?', whereArgs: [key]);

      Future<int> zeilen() async =>
          ((await db!.rawQuery('SELECT count(*) AS n FROM cats')).first['n']
                  as num)
              .toInt();

      test(
        'ohne Grenze bleibt alles im Zwischenspeicher (Gegenprobe)',
        () async {
          if (isWeb) return;
          final box = collection.openBox<Map>('cats');
          for (var i = 0; i < 50; i++) {
            await box.put('k$i', gross);
          }
          await zeileLoeschen('k0');
          // Die Zeile ist weg, der Wert kommt noch aus dem Zwischenspeicher.
          expect(await box.get('k0'), gross);
          expect(box.cacheEintraege, 50);
        },
      );

      test('mit Grenze fallen die ältesten Einträge heraus', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')..cacheGrenzeZeichen = 10000;
        for (var i = 0; i < 50; i++) {
          await box.put('k$i', gross);
        }
        expect(box.cacheZeichen, lessThanOrEqualTo(10000));
        expect(box.cacheEintraege, lessThan(12));
        // Herausgefallen heißt: wieder aus der Datenbank gelesen.
        expect(await box.get('k0'), gross);
        await zeileLoeschen('k1');
        expect(await box.get('k1'), null);
        // Der jüngste Eintrag steht noch im Zwischenspeicher.
        await zeileLoeschen('k49');
        expect(await box.get('k49'), gross);
      });

      test('ein Treffer zählt als Benutzung', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')..cacheGrenzeZeichen = 5500;
        for (var i = 0; i < 5; i++) {
          await box.put('k$i', gross);
        }
        expect(await box.get('k0'), gross); // k0 ist jetzt der jüngste
        await box.put('k5', gross); // verdrängt k1, nicht k0
        await zeileLoeschen('k0');
        await zeileLoeschen('k1');
        expect(await box.get('k0'), gross);
        expect(await box.get('k1'), null);
      });

      test('in einer Transaktion Geschriebenes bleibt bis zum Abschluss '
          'lesbar, danach gilt die Grenze', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')..cacheGrenzeZeichen = 10000;
        await box.put('alt', data);
        await collection.transaction(() async {
          for (var i = 0; i < 50; i++) {
            await box.put('k$i', gross);
          }
          await box.delete('alt');
          // Noch nichts davon steht in der Datenbank.
          expect(await zeilen(), 1);
          for (var i = 0; i < 50; i++) {
            expect(await box.get('k$i'), gross, reason: 'k$i');
          }
          expect(await box.get('alt'), null);
          expect(await box.getAll(['k0', 'alt', 'k49']), [gross, null, gross]);
        });
        expect(box.cacheZeichen, lessThanOrEqualTo(10000));
        expect(box.cacheEintraege, lessThan(12));
        expect(await zeilen(), 50);
        expect(await box.get('k0'), gross);
        expect(await box.get('alt'), null);
      });

      test('gelöschte Schlüssel bleiben nicht als Platzhalter stehen', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')
          ..cacheGrenzeZeichen = 1000000;
        for (var i = 0; i < 50; i++) {
          await box.put('k$i', data);
        }
        await collection.transaction(() async {
          await box.deleteAll([for (var i = 0; i < 25; i++) 'k$i']);
        });
        await box.delete('k25');
        expect(box.cacheEintraege, 24);
        expect(await box.get('k3'), null);
        expect(await box.get('k25'), null);
        expect(await box.get('k26'), data);
      });

      test('auch „gibt es nicht“ zählt gegen die Grenze', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')..cacheGrenzeZeichen = 400;
        for (var i = 0; i < 500; i++) {
          expect(await box.get('fehlt-$i'), null);
        }
        expect(box.cacheEintraege, lessThan(60));
      });

      test('ein während der Abfrage geschriebener Wert gilt', () async {
        if (isWeb) return;
        final box = collection.openBox<Map>('cats')..cacheGrenzeZeichen = 10000;
        await box.put('fluffy', data);
        box.clearQuickAccessCache();
        await collection.transaction(() async {
          final lesen = box.get('fluffy'); // Abfrage unterwegs
          await box.put('fluffy', data2); // gesammelt, noch nicht gespeichert
          await lesen;
          expect(await box.get('fluffy'), data2);
        });
        expect(await box.get('fluffy'), data2);
      });
    });

    test('Box.close', () async {
      await collection.close();
    });

    test('Collection.deleteDatabase', () async {
      await collection.deleteDatabase(
        db?.path ?? '',
        isWeb ? null : databaseFactoryFfi,
      );
    });

    // 05.09.2026 (Agent Ecosystem): Wartetor — Zugriffe waehrend des Schlafens
    // warten bis aufwachen(), statt mit database_closed zu scheitern.
    test('schlafen: Zugriff wartet bis aufwachen', () async {
      if (isWeb) return;
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      await collection.schlafen();
      expect(collection.schlaeft, isTrue);
      expect(collection.istOffen, isFalse);
      var fertig = false;
      // getAllKeys geht immer an die Datenbank (get koennte aus dem Box-Cache kommen).
      final wartend = box.getAllKeys().then((v) {
        fertig = true;
        return v;
      });
      await Future.delayed(const Duration(milliseconds: 50));
      expect(fertig, isFalse, reason: 'darf nicht gegen die geschlossene DB laufen');
      final neu = await databaseFactoryFfi.openDatabase(':memory:');
      await BoxCollection.open('testbox', boxNames, sqfliteDatabase: neu,
          sqfliteFactory: databaseFactoryFfi);
      collection.aufwachen(neu);
      await wartend;
      expect(fertig, isTrue);
      expect(collection.istOffen, isTrue);
      await box.put('loki', data2);
      expect(await box.get('loki'), data2);
    });

    test('close waehrend des Schlafens: Wartende bekommen einen Fehler', () async {
      if (isWeb) return;
      final box = collection.openBox<Map>('cats');
      await collection.schlafen();
      final wartend = box.getAllKeys();
      final erwartung = expectLater(wartend, throwsA(isA<StateError>()));
      await collection.close();
      await erwartung;
    });

    test('schlafen mit wiederoeffnen: Zugriff oeffnet die Verbindung selbst', () async {
      if (isWeb) return;
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      var aufrufe = 0;
      collection.wiederoeffnen = () async {
        aufrufe++;
        final neu = await databaseFactoryFfi.openDatabase(':memory:');
        await BoxCollection.open('testbox', boxNames, sqfliteDatabase: neu,
            sqfliteFactory: databaseFactoryFfi);
        return neu;
      };
      await collection.schlafen();
      // Zwei gleichzeitige Zugriffe — nur EIN Wiederoeffnen.
      final a = box.getAllKeys();
      final b = box.getAllValues();
      await Future.wait([a, b]);
      expect(aufrufe, 1);
      expect(collection.istOffen, isTrue);
      await box.put('loki', data2);
      expect(await box.get('loki'), data2);
    });

    test('schlafen im Hintergrund: Zugriff wartet, wiederoeffnen bleibt aus', () async {
      if (isWeb) return;
      final box = collection.openBox<Map>('cats');
      await box.put('fluffy', data);
      var aufrufe = 0;
      collection.wiederoeffnen = () async {
        aufrufe++;
        final neu = await databaseFactoryFfi.openDatabase(':memory:');
        await BoxCollection.open('testbox', boxNames, sqfliteDatabase: neu,
            sqfliteFactory: databaseFactoryFfi);
        return neu;
      };
      collection.imHintergrund = true;
      await collection.schlafen();
      var fertig = false;
      final zugriff = box.getAllKeys().then((k) {
        fertig = true;
        return k;
      });
      await Future.delayed(const Duration(milliseconds: 200));
      // Im Hintergrund: kein Wiederoeffnen, der Zugriff wartet am Tor.
      expect(aufrufe, 0);
      expect(fertig, isFalse);
      expect(collection.istOffen, isFalse);
      // Zurueck im Vordergrund oeffnet die App die Verbindung selbst.
      collection.imHintergrund = false;
      final neu = await databaseFactoryFfi.openDatabase(':memory:');
      await BoxCollection.open('testbox', boxNames, sqfliteDatabase: neu,
          sqfliteFactory: databaseFactoryFfi);
      collection.aufwachen(neu);
      await zugriff;
      expect(fertig, isTrue);
      expect(aufrufe, 0);
    });

    test('schlafen mit scheiterndem wiederoeffnen: Fehler statt ewig warten', () async {
      if (isWeb) return;
      final box = collection.openBox<Map>('cats');
      collection.wiederoeffnen = () async => throw Exception('Schluessel nicht lesbar');
      await collection.schlafen();
      // Kurze Wartezeit fuer den Test.
      final wartend = box.getAllKeys().timeout(const Duration(seconds: 3), onTimeout: () => throw TimeoutException('x'));
      await expectLater(wartend, throwsA(anything));
    });
  });
}
