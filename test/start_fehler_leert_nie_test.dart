// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Ein vorübergehender Fehler in init() NACH dem Öffnen der Datenbank darf
// die gespeicherte Sitzung nie leeren (22.12.2026). Vorher rief der letzte
// catch-Block von init() bei jedem Fehler clear(): Konto, Olm-Konto und
// Raumschlüssel waren weg; scheiterte auch das Leeren (Datei gesperrt),
// wurde die Datenbankdatei gelöscht.
//
// Echte SQLite-Datei in einem Wegwerf-Ordner, kein Netz.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:matrix/matrix.dart';
// Für die Gegenprobe gegen den Stand vor dem Export aus matrix.dart.
// ignore: unnecessary_import
import 'package:matrix/src/utils/client_init_exception.dart';
import 'fake_client.dart' show pickledOlmAccount;

const _name = 'startfehler';
const _raum = '!raum:fakeServer.notExisting';
const _sitzung = 'sitzung-1';

/// Datenbank, deren Schreiben des Kontos ([insertClient], [updateClient]) die
/// nächsten [sperren] Aufrufe mit dem Fehler einer gesperrten Datei scheitern
/// lässt — und auf Wunsch, wie eine anhaltende Sperre, auch das Leeren.
class _GesperrteDatenbank extends MatrixSdkDatabase {
  int sperren = 0;
  int lesenSperren = 0;
  bool leerenGesperrt = false;
  int geleert = 0;
  int geloescht = 0;

  _GesperrteDatenbank(
    super.name, {
    super.database,
    super.sqfliteFactory,
    super.fileStorageLocation,
  }) : super.buildWithoutOpen();

  static Exception fehler() => Exception(
    'SqfliteFfiException(sqlite_error: 5, , SqliteException(5): '
    'while executing statement, database is locked, database is locked '
    '(code 5))',
  );

  @override
  Future<void> updateClient(
    String homeserverUrl,
    String token,
    DateTime? tokenExpiresAt,
    String? refreshToken,
    String userId,
    String? deviceId,
    String? deviceName,
    String? prevBatch,
    String? olmAccount,
    String? oidcClientId,
  ) {
    if (sperren > 0) {
      sperren--;
      throw fehler();
    }
    return super.updateClient(
      homeserverUrl,
      token,
      tokenExpiresAt,
      refreshToken,
      userId,
      deviceId,
      deviceName,
      prevBatch,
      olmAccount,
      oidcClientId,
    );
  }

  // Mit dieser Datenbank trägt das gespeicherte Konto keine `client_id`;
  // init() schreibt das Konto deshalb bei JEDEM Start über insertClient
  // (gemessen: updateClient wird beim Start nicht gerufen).
  @override
  Future<int> insertClient(
    String name,
    String homeserverUrl,
    String token,
    DateTime? tokenExpiresAt,
    String? refreshToken,
    String userId,
    String? deviceId,
    String? deviceName,
    String? prevBatch,
    String? olmAccount,
    String? oidcClientId,
  ) {
    if (sperren > 0) {
      sperren--;
      throw fehler();
    }
    return super.insertClient(
      name,
      homeserverUrl,
      token,
      tokenExpiresAt,
      refreshToken,
      userId,
      deviceId,
      deviceName,
      prevBatch,
      olmAccount,
      oidcClientId,
    );
  }

  @override
  Future<Map<String, dynamic>?> getClient(String name) {
    if (lesenSperren > 0) {
      lesenSperren--;
      throw fehler();
    }
    return super.getClient(name);
  }

  @override
  Future<void> clear() {
    geleert++;
    if (leerenGesperrt) throw fehler();
    return super.clear();
  }

  @override
  Future<void> delete() {
    geloescht++;
    return super.delete();
  }
}

void main() {
  group('Startfehler leert nie', tags: 'olm', () {
    late Directory ordner;
    late String pfad;

    Future<_GesperrteDatenbank> oeffnen() async {
      final db = _GesperrteDatenbank(
        _name,
        database: await databaseFactoryFfi.openDatabase(
          pfad,
          options: OpenDatabaseOptions(singleInstance: false),
        ),
        sqfliteFactory: databaseFactoryFfi,
        fileStorageLocation: Directory(p.join(ordner.path, 'dateien')).uri,
      );
      await db.open();
      return db;
    }

    Client client(DatabaseApi db) =>
        Client(_name, httpClient: FakeMatrixApi(), database: db);

    /// Meldet an, legt einen Raumschlüssel ab und schließt wieder.
    Future<void> sitzungAnlegen() async {
      final db = await oeffnen();
      final c = client(db);
      FakeMatrixApi.client = c;
      await c.checkHomeserver(
        Uri.parse('https://fakeServer.notExisting'),
        checkWellKnown: false,
      );
      await c.init(
        newToken: 'abcd',
        newUserID: '@test:fakeServer.notExisting',
        newHomeserver: c.homeserver,
        newDeviceName: 'Startfehler',
        newDeviceID: 'GHTYAJCE',
        newOlmAccount: pickledOlmAccount,
        waitForFirstSync: false,
      );
      await c.abortSync();
      await db.storeInboundGroupSession(
        _raum,
        _sitzung,
        'pickle',
        '{}',
        '{}',
        '{}',
        'senderKey',
        'senderClaimedKey',
      );
      await c.dispose();
    }

    /// Was nach dem Vorfall in der Datei steht — über eine frische Verbindung.
    Future<({bool datei, bool konto, bool olm, int schluessel})>
    bestand() async {
      if (!File(pfad).existsSync()) {
        return (datei: false, konto: false, olm: false, schluessel: 0);
      }
      final db = await oeffnen();
      try {
        final konto = await db.getClient(_name);
        return (
          datei: true,
          konto: konto?['token'] == 'abcd',
          olm: (konto?['olm_account'] as String?)?.isNotEmpty ?? false,
          schluessel: (await db.getAllInboundGroupSessions()).length,
        );
      } finally {
        await db.close();
      }
    }

    setUpAll(() async {
      await vod.init(wasmPath: './pkg/', libraryPath: './rust/target/debug/');
    });

    setUp(() async {
      ordner = await Directory.systemTemp.createTemp('startfehler_');
      pfad = p.join(ordner.path, '$_name.sqlite');
      await sitzungAnlegen();
    });

    test('Ausgangslage: Konto, Olm-Konto und Raumschlüssel liegen in der '
        'Datei', () async {
      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
    });

    test('Datei nur gesperrt (echte SQLite-Sperre einer zweiten Verbindung): '
        'nach der Freigabe sind Anmeldung und Schlüssel unverändert '
        'da', () async {
      // Die Datenbank ist schon offen (wie in der App nach dem Öffnen) …
      final verbindung = await databaseFactoryFfi.openDatabase(
        pfad,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      // Ohne Wartezeit auf die Sperre, sonst dauert der Test nur länger.
      await verbindung.rawQuery('PRAGMA busy_timeout = 0');
      final db = _GesperrteDatenbank(
        _name,
        database: verbindung,
        sqfliteFactory: databaseFactoryFfi,
        fileStorageLocation: Directory(p.join(ordner.path, 'dateien')).uri,
      );
      await db.open();
      final c = client(db);
      FakeMatrixApi.client = c;
      final vorher = await File(pfad).readAsBytes();

      // … da nimmt eine zweite Verbindung die Datei exklusiv — wie ein
      // zweiter Prozess oder ein Virenscanner mitten im Start.
      final fremd = await databaseFactoryFfi.openDatabase(
        pfad,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await fremd.execute('BEGIN EXCLUSIVE');

      Object? fehler;
      try {
        await c.init(waitForFirstSync: false);
      } catch (e) {
        fehler = e;
      }
      expect(
        fehler,
        isA<ClientInitException>(),
        reason: 'die Sperre hat in init() nicht gegriffen',
      );
      expect(
        (fehler as ClientInitException).originalException.toString(),
        contains('database is locked'),
        reason: 'anderer Fehler als die Sperre',
      );
      expect(db.geleert, 0, reason: 'clear() der Datenbank lief');
      expect(db.geloescht, 0, reason: 'delete() der Datenbank lief');
      expect(File(pfad).existsSync(), isTrue);

      // Freigabe: die fremde Verbindung gibt die Datei wieder her.
      await fremd.execute('ROLLBACK');
      await fremd.close();
      expect(
        await File(pfad).readAsBytes(),
        vorher,
        reason: 'die Datei wurde während der Sperre verändert',
      );

      // Derselbe Client (wie die Startwiederholung der App) startet jetzt.
      await c.init(waitForFirstSync: false);
      expect(c.isLogged(), isTrue);
      expect(c.accessToken, 'abcd');
      expect(c.deviceID, 'GHTYAJCE');
      expect(c.encryption?.pickledOlmAccount, isNotNull);
      await c.abortSync();
      await c.dispose();

      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
    });

    test('Schreiben des Kontos wirft einmal „database is locked“: nichts wird '
        'geleert, der nächste Anlauf gelingt', () async {
      final db = await oeffnen();
      db.sperren = 1;
      final c = client(db);
      FakeMatrixApi.client = c;

      Object? fehler;
      try {
        await c.init(waitForFirstSync: false);
      } catch (e) {
        fehler = e;
      }
      expect(fehler, isA<ClientInitException>());
      expect(db.geleert, 0, reason: 'clear() der Datenbank lief');
      expect(db.geloescht, 0, reason: 'delete() der Datenbank lief');
      expect(_erhalten(fehler), isTrue);
      // Der Arbeitsspeicher ist zurückgesetzt, init() darf erneut laufen.
      expect(c.isLogged(), isFalse);
      expect(c.encryption, isNull);

      await c.init(waitForFirstSync: false);
      expect(c.isLogged(), isTrue);
      expect(c.userID, '@test:fakeServer.notExisting');
      expect(c.deviceID, 'GHTYAJCE');
      expect(c.encryption?.pickledOlmAccount, isNotNull);
      expect(c.onLoginStateChanged.value, LoginState.loggedIn);
      await c.abortSync();
      await c.dispose();

      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
    });

    test('Sperre hält an (auch das Leeren scheiterte früher): die Datei '
        'wird nicht gelöscht', () async {
      final db = await oeffnen();
      db
        ..sperren = 1
        ..leerenGesperrt = true;
      final c = client(db);
      FakeMatrixApi.client = c;

      await expectLater(
        c.init(waitForFirstSync: false),
        throwsA(isA<ClientInitException>()),
      );
      final geloescht = db.geloescht;
      await c.dispose();

      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
      expect(geloescht, 0, reason: 'delete() der Datenbank lief');
    });

    test('Beleg des Schadens: nach EINEM gescheiterten Start stehen Konto, '
        'Olm-Konto und Raumschlüssel noch in der Datei', () async {
      final db = await oeffnen();
      db.sperren = 1;
      final c = client(db);
      FakeMatrixApi.client = c;
      await expectLater(
        c.init(waitForFirstSync: false),
        throwsA(isA<ClientInitException>()),
      );
      await c.dispose();

      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
    });

    test('Lesen des Kontos scheitert: ob es ein Konto gibt, ist unbekannt — '
        'auch dann wird nichts geleert', () async {
      final db = await oeffnen();
      db.lesenSperren = 1;
      final c = client(db);
      FakeMatrixApi.client = c;

      Object? fehler;
      try {
        await c.init(waitForFirstSync: false);
      } catch (e) {
        fehler = e;
      }
      expect(fehler, isA<ClientInitException>());
      expect(db.geleert, 0, reason: 'clear() der Datenbank lief');
      expect(_erhalten(fehler), isTrue);
      await c.dispose();

      expect(await bestand(), (
        datei: true,
        konto: true,
        olm: true,
        schluessel: 1,
      ));
    });

    test('Frische Anmeldung (newToken) scheitert: wie bisher wird '
        'aufgeräumt', () async {
      final db = await oeffnen();
      db.sperren = 1;
      final c = client(db);
      FakeMatrixApi.client = c;
      await c.checkHomeserver(
        Uri.parse('https://fakeServer.notExisting'),
        checkWellKnown: false,
      );

      Object? fehler;
      try {
        await c.init(
          newToken: 'neu',
          newUserID: '@test:fakeServer.notExisting',
          newHomeserver: c.homeserver,
          newDeviceName: 'Startfehler',
          newDeviceID: 'NEUESGERAET',
          waitForFirstSync: false,
        );
      } catch (e) {
        fehler = e;
      }
      expect(fehler, isA<ClientInitException>());
      expect(_erhalten(fehler), isNot(true));
      expect(db.geleert, 1);
      await c.dispose();
    });

    test('Ohne gespeichertes Konto: init() meldet „nicht angemeldet“ und '
        'wirft nicht', () async {
      final leer = await Directory.systemTemp.createTemp('startfehler_leer_');
      pfad = p.join(leer.path, '$_name.sqlite');
      final db = await oeffnen();
      final c = client(db);
      await c.init(waitForFirstSync: false);
      expect(c.isLogged(), isFalse);
      expect(c.onLoginStateChanged.value, LoginState.loggedOut);
      await c.dispose();
    });
  });
}

/// `datenbankErhalten` der Ausnahme; `null` auf einem Stand, der das Feld
/// noch nicht kennt (Gegenprobe gegen den alten Stand ohne Umbau des Tests).
bool? _erhalten(Object? fehler) {
  try {
    return (fehler as dynamic).datenbankErhalten as bool;
  } on NoSuchMethodError {
    return null;
  }
}
