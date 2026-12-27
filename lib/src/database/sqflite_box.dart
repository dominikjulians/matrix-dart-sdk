// SPDX-FileCopyrightText: 2019-Present Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';

import 'package:sqflite_common/sqflite.dart';

import '../../matrix.dart';
import 'zone_transaction_mixin.dart';

/// Key-Value store abstraction over Sqflite so that the sdk database can use
/// a single interface for all platforms. API is inspired by Hive.
class BoxCollection with ZoneTransactionMixin {
  // 04.09.2026 (Agent Ecosystem, iOS 0xdead10cc): nicht mehr final, damit die
  // Datenbank fuer den Hintergrund geschlossen und beim Zurueckkehren durch
  // eine frisch geoeffnete Verbindung ersetzt werden kann (schlafen/aufwachen).
  Database _db;

  // 05.09.2026 (Agent Ecosystem): Wartetor fuer den Hintergrund. Solange die
  // Verbindung schlaeft, warten alle Zugriffe hier, statt gegen die
  // geschlossene Datenbank zu laufen (DatabaseException database_closed in
  // Room.getTimeline, gesehen in Bau 3693). [aufwachen] oeffnet das Tor,
  // [close] laesst Wartende mit einem klaren Fehler los.
  Completer<void>? _schlaf;

  /// Selbstheilung (05./06.09.2026): Die App hinterlegt hier, wie die
  /// Verbindung neu zu oeffnen ist (gleiche Datei, gleicher Schluessel).
  /// Trifft ein Zugriff auf das geschlossene Tor, wird NICHT passiv gewartet,
  /// sondern die Verbindung sofort wieder geoeffnet — sonst haengt die App
  /// in einem Zustand fest, in dem jeder Chat „database_closed" zeigt, wenn
  /// das Wiederoeffnen beim Zurueckkehren einmal scheiterte.
  Future<Database> Function()? wiederoeffnen;
  Future<void>? _wiederoeffnenLaeuft;

  /// Hintergrund (06.09.2026, iOS 0xdead10cc): Solange die App im Hintergrund
  /// ist, darf die Selbstheilung die Datei NICHT wieder oeffnen — jede offene
  /// SQLite-Verbindung auf die Datei im geteilten Container laesst iOS die App
  /// beim Einfrieren abschiessen. Zugriffe warten dann am Tor, bis die App
  /// zurueckkehrt ([aufwachen]). Die App setzt das Feld vor [schlafen] und
  /// nimmt es beim Zurueckkehren zurueck.
  bool imHintergrund = false;

  static const wartezeitTor = Duration(seconds: 20);

  Future<Database> get _bereit async {
    final tor = _schlaf;
    if (tor == null) return _db;
    final oeffnen = wiederoeffnen;
    if (oeffnen != null && !imHintergrund) {
      _wiederoeffnenLaeuft ??= () async {
        final uhr = Stopwatch()..start();
        try {
          aufwachen(await oeffnen());
          Logs().i(
            '[Hintergrund] Datenbank beim Zugriff selbst wieder geoeffnet '
            'in ${uhr.elapsedMilliseconds} ms',
          );
        } finally {
          _wiederoeffnenLaeuft = null;
        }
      }();
      try {
        await _wiederoeffnenLaeuft;
      } catch (e) {
        // Wiederoeffnen gescheitert: unten weiter warten, ein spaeterer
        // Zugriff versucht es erneut.
        Logs().w('[Hintergrund] Datenbank nicht selbst wieder geoeffnet', e);
      }
      if (_schlaf == null) return _db;
    }
    await tor.future.timeout(
      wartezeitTor,
      onTimeout: () => throw StateError(
        'Die Datenbank konnte nach dem Hintergrund nicht wieder geoeffnet '
        'werden. Bitte die App einmal schliessen und neu starten.',
      ),
    );
    return _db;
  }

  final Set<String> boxNames;
  final String name;

  BoxCollection(this._db, this.boxNames, this.name);

  static Future<BoxCollection> open(
    String name,
    Set<String> boxNames, {
    Object? sqfliteDatabase,
    DatabaseFactory? sqfliteFactory,
    dynamic idbFactory,
    int version = 1,
  }) async {
    if (sqfliteDatabase is! Database) {
      throw ('You must provide a Database `sqfliteDatabase` for use on native.');
    }
    final batch = sqfliteDatabase.batch();
    for (final name in boxNames) {
      batch.execute(
        'CREATE TABLE IF NOT EXISTS $name (k TEXT PRIMARY KEY NOT NULL, v TEXT)',
      );
      batch.execute('CREATE INDEX IF NOT EXISTS k_index ON $name (k)');
    }
    await batch.commit(noResult: true);
    return BoxCollection(sqfliteDatabase, boxNames, name);
  }

  Box<V> openBox<V>(String name) {
    if (!boxNames.contains(name)) {
      throw ('Box with name $name is not in the known box names of this collection.');
    }
    return Box<V>(name, this);
  }

  Batch? _activeBatch;

  /// Fork 22.12.2026 (Speicher): Tiefe laufender [transaction]-Aufrufe und
  /// die Boxen mit begrenztem Zwischenspeicher, die darin geschrieben haben.
  /// Verdrängt wird erst nach dem Abschluss der äußersten Transaktion — bis
  /// dahin steht das Geschriebene nur im Zwischenspeicher, nicht in der
  /// Datenbank ([Box.cacheGrenzeZeichen]).
  int _transaktionsTiefe = 0;
  final Set<Box> _zuBegrenzen = {};

  bool get _schreibtGesammelt => _transaktionsTiefe > 0 || _activeBatch != null;

  Future<void> transaction(
    Future<void> Function() action, {
    List<String>? boxNames,
    bool readOnly = false,
  }) => zoneTransaction(() async {
    final db = await _bereit;
    final batch = db.batch();
    _activeBatch = batch;
    _transaktionsTiefe++;
    try {
      await action();
      _activeBatch = null;
      await batch.commit(noResult: true);
    } finally {
      _transaktionsTiefe--;
      if (_transaktionsTiefe == 0 && _activeBatch == null) {
        final boxen = _zuBegrenzen.toList();
        _zuBegrenzen.clear();
        for (final box in boxen) {
          box._nachTransaktion();
        }
      }
    }
  });

  /// Fork 31.10.2026: [aktion] exklusiv auf der Verbindung (unter der
  /// Transaktionssperre), für Wartung neben dem laufenden SDK.
  Future<void> exklusiv(Future<void> Function(Database db) aktion) =>
      zoneTransaction(() async => aktion(await _bereit));

  Future<void> clear() => transaction(() async {
    final db = await _bereit;
    for (final name in boxNames) {
      await db.delete(name);
    }
  });

  Future<void> close() => zoneTransaction(() async {
    // Endgueltig zu: Wartende nicht ewig haengen lassen.
    final tor = _schlaf;
    if (tor != null && !tor.isCompleted) {
      tor.completeError(StateError('Datenbank wurde geschlossen'));
    }
    _schlaf = null;
    if (_db.isOpen) await _db.close();
  });

  /// Schliesst die SQLite-Verbindung fuer den Hintergrund (iOS: eine offene
  /// Verbindung auf eine Datei im geteilten App-Group-Container haelt beim
  /// Einfrieren eine Sperre, iOS beendet die App dann mit 0xdead10cc).
  /// Laufende Transaktionen werden abgewartet. Danach sind alle Zugriffe bis
  /// [aufwachen] Fehler — der Aufrufer sorgt dafuer, dass nichts mehr laeuft.
  Future<void> schlafen() {
    _schlaf ??= Completer<void>();
    return zoneTransaction(_db.close);
  }

  /// Setzt eine neu geoeffnete Verbindung auf dieselbe Datei ein. Die Boxen
  /// bleiben gueltig, sie greifen ueber diese Collection auf [_db] zu.
  void aufwachen(Database db) {
    _db = db;
    final tor = _schlaf;
    _schlaf = null;
    if (tor != null && !tor.isCompleted) tor.complete();
  }

  bool get istOffen => _schlaf == null && _db.isOpen;

  /// Fuer Tests: wartet gerade jemand am Tor?
  bool get schlaeft => _schlaf != null;

  @Deprecated('use collection.deleteDatabase now')
  static Future<void> delete(String path, [dynamic factory]) =>
      (factory ?? databaseFactory).deleteDatabase(path);

  Future<void> deleteDatabase(String path, [dynamic factory]) async {
    await close();
    await (factory ?? databaseFactory).deleteDatabase(path);
  }
}

class Box<V> {
  final String name;
  final BoxCollection boxCollection;
  final Map<String, V?> _quickAccessCache = {};

  /// _quickAccessCachedKeys is only used to make sure that if you fetch all keys from a
  /// box, you do not need to have an expensive read operation twice. There is
  /// no other usage for this at the moment. So the cache is never partial.
  /// Once the keys are cached, they need to be updated when changed in put and
  /// delete* so that the cache does not become outdated.
  Set<String>? _quickAccessCachedKeys;

  /// Fork 22.12.2026 (Speicher): Obergrenze des Zwischenspeichers dieser Box
  /// in Zeichen des gespeicherten Textes (JSON); `null` = unbegrenzt, wie
  /// bisher. Ohne Grenze bleibt JEDER je gelesene oder geschriebene Wert bis
  /// zum Ende des Prozesses im Arbeitsspeicher — gemessen an der Ereignis-Box:
  /// rund 2 Byte Heap je Zeichen, auch nachdem die Zeile aus der Datenbank
  /// gelöscht ist. Mit Grenze fallen die am längsten nicht benutzten Einträge
  /// heraus (sie werden bei Bedarf wieder aus der Datenbank gelesen), und
  /// gelöschte Schlüssel bleiben nicht als Platzhalter stehen. Was in einer
  /// laufenden Transaktion geschrieben oder gelöscht wurde, bleibt bis zu
  /// ihrem Abschluss im Zwischenspeicher — erst dann steht es in der
  /// Datenbank.
  int? get cacheGrenzeZeichen => _cacheGrenzeZeichen;
  int? _cacheGrenzeZeichen;
  set cacheGrenzeZeichen(int? grenze) {
    _cacheGrenzeZeichen = grenze;
    if (grenze == null) {
      _cacheGroesse.clear();
      _geloescht.clear();
      _cacheZeichen = 0;
      return;
    }
    // Größen bisheriger Einträge sind unbekannt: neu anfangen.
    clearQuickAccessCache();
  }

  final Map<String, int> _cacheGroesse = {};
  final Set<String> _geloescht = {};
  int _cacheZeichen = 0;

  /// Einträge und gezählte Zeichen im Zwischenspeicher (Messung, Tests).
  int get cacheEintraege => _quickAccessCache.length;
  int get cacheZeichen => _cacheZeichen;

  void _merken(String key, V? value, int groesse, {bool geloescht = false}) {
    if (_cacheGrenzeZeichen == null) {
      _quickAccessCache[key] = value;
      return;
    }
    // Neu einreihen: zuletzt benutzt steht hinten.
    _quickAccessCache.remove(key);
    _cacheZeichen -= _cacheGroesse.remove(key) ?? 0;
    _geloescht.remove(key);
    final gesammelt = boxCollection._schreibtGesammelt;
    if (geloescht && !gesammelt) return; // steht schon so in der Datenbank
    // Der Schlüssel zählt mit: auch ein leerer Eintrag („gibt es nicht“)
    // kostet Platz, und ihre Zahl bliebe sonst ohne Grenze.
    groesse += key.length;
    _quickAccessCache[key] = value;
    _cacheGroesse[key] = groesse;
    _cacheZeichen += groesse;
    if (geloescht) _geloescht.add(key);
    if (gesammelt) {
      boxCollection._zuBegrenzen.add(this);
    } else {
      _verdraengen();
    }
  }

  /// Treffer zählt als Benutzung.
  V? _treffer(String key) {
    final value = _quickAccessCache[key];
    if (_cacheGrenzeZeichen != null && !_geloescht.contains(key)) {
      _quickAccessCache.remove(key);
      _quickAccessCache[key] = value;
    }
    return value;
  }

  void _nachTransaktion() {
    for (final key in _geloescht) {
      _quickAccessCache.remove(key);
      _cacheZeichen -= _cacheGroesse.remove(key) ?? 0;
    }
    _geloescht.clear();
    _verdraengen();
  }

  void _verdraengen() {
    final grenze = _cacheGrenzeZeichen;
    if (grenze == null || _cacheZeichen <= grenze) return;
    final weg = <String>[];
    var frei = 0;
    for (final key in _quickAccessCache.keys) {
      if (_cacheZeichen - frei <= grenze) break;
      weg.add(key);
      frei += _cacheGroesse[key] ?? 0;
    }
    for (final key in weg) {
      _quickAccessCache.remove(key);
      _cacheZeichen -= _cacheGroesse.remove(key) ?? 0;
    }
  }

  static const Set<Type> allowedValueTypes = {
    List<dynamic>,
    Map<dynamic, dynamic>,
    String,
    int,
    double,
    bool,
  };

  Box(this.name, this.boxCollection) {
    if (!allowedValueTypes.any((type) => V == type)) {
      throw Exception(
        'Illegal value type for Box: "$V". Must be one of $allowedValueTypes',
      );
    }
  }

  String? _toString(V? value) {
    if (value == null) return null;
    switch (V) {
      case const (List<dynamic>):
      case const (Map<dynamic, dynamic>):
        return jsonEncode(value);
      case const (String):
      case const (int):
      case const (double):
      case const (bool):
      default:
        return value.toString();
    }
  }

  V? _fromString(Object? value) {
    if (value == null) return null;
    if (value is! String) {
      throw Exception(
        'Wrong database type! Expected String but got one of type ${value.runtimeType}',
      );
    }
    switch (V) {
      case const (int):
        return int.parse(value) as V;
      case const (double):
        return double.parse(value) as V;
      case const (bool):
        return (value == 'true') as V;
      case const (List<dynamic>):
        return List.unmodifiable(jsonDecode(value)) as V;
      case const (Map<dynamic, dynamic>):
        return Map.unmodifiable(jsonDecode(value)) as V;
      case const (String):
      default:
        return value as V;
    }
  }

  Future<List<String>> getAllKeys([Transaction? txn]) async {
    if (_quickAccessCachedKeys != null) return _quickAccessCachedKeys!.toList();

    final executor = txn ?? await boxCollection._bereit;

    final result = await executor.query(name, columns: ['k']);
    final keys = result.map((row) => row['k'] as String).toList();

    _quickAccessCachedKeys = keys.toSet();
    return keys;
  }

  Future<Map<String, V>> getAllValues([Transaction? txn]) async {
    final executor = txn ?? await boxCollection._bereit;

    final result = await executor.query(name);
    return Map.fromEntries(
      result.map(
        (row) => MapEntry(row['k'] as String, _fromString(row['v']) as V),
      ),
    );
  }

  Future<V?> get(String key, [Transaction? txn]) async {
    if (_quickAccessCache.containsKey(key)) return _treffer(key);

    final executor = txn ?? await boxCollection._bereit;

    final result = await executor.query(
      name,
      columns: ['v'],
      where: 'k = ?',
      whereArgs: [key],
    );

    // Während der Abfrage geschrieben oder gelöscht: das gilt, nicht die
    // (ältere) Zeile aus der Datenbank.
    if (_quickAccessCache.containsKey(key)) return _treffer(key);

    final roh = result.isEmpty ? null : result.single['v'];
    final value = _fromString(roh);
    _merken(key, value, roh is String ? roh.length : 0);
    return value;
  }

  Future<List<V?>> getAll(List<String> keys, [Transaction? txn]) async {
    if (!keys.any((key) => !_quickAccessCache.containsKey(key))) {
      return keys.map(_treffer).toList();
    }

    // The SQL operation might fail with more than 1000 keys. We define some
    // buffer here and half the amount of keys recursively for this situation.
    const getAllMax = 800;
    if (keys.length > getAllMax) {
      final half = keys.length ~/ 2;
      return [
        ...(await getAll(keys.sublist(0, half))),
        ...(await getAll(keys.sublist(half))),
      ];
    }

    final executor = txn ?? await boxCollection._bereit;

    final list = <V?>[];

    final result = await executor.query(
      name,
      where: 'k IN (${keys.map((_) => '?').join(',')})',
      whereArgs: keys,
    );
    final resultMap = <String, V?>{};
    for (final row in result) {
      final key = row['k'] as String;
      // Während der Abfrage geschrieben oder gelöscht: das gilt.
      if (_quickAccessCache.containsKey(key)) {
        resultMap[key] = _quickAccessCache[key];
        continue;
      }
      final roh = row['v'];
      final value = _fromString(roh);
      resultMap[key] = value;
      _merken(key, value, roh is String ? roh.length : 0);
    }

    // We want to make sure that they values are returnd in the exact same
    // order than the given keys. That's why we do this instead of just return
    // `resultMap.values`.
    list.addAll(
      keys.map(
        (key) => resultMap.containsKey(key)
            ? resultMap[key]
            : _quickAccessCache[key],
      ),
    );

    return list;
  }

  Future<void> put(String key, V val) async {
    final txn = boxCollection._activeBatch;

    final text = _toString(val);
    final params = {'k': key, 'v': text};
    if (txn == null) {
      await (await boxCollection._bereit).insert(
        name,
        params,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } else {
      txn.insert(name, params, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    _merken(key, val, text?.length ?? 0);
    _quickAccessCachedKeys?.add(key);
    return;
  }

  /// Fork 27.12.2026 (Dauerlast): [element] vorn (mit [hinten] am Ende) an
  /// die gespeicherte JSON-Liste [key] anfügen, statt die ganze Liste neu zu
  /// schreiben. In der Datenbank steht danach Zeichen für Zeichen dasselbe
  /// wie nach [put]; ältere Fassungen lesen es unverändert.
  ///
  /// [neu] ist die vollständige Liste NACH dem Anfügen (für den
  /// Zwischenspeicher). Steht darin nur das eine Element, gab es vorher keine
  /// Liste zum Anfügen — dann schreibt [put].
  Future<void> listeAnfuegen(
    String key,
    V neu,
    Object element, {
    bool hinten = false,
  }) async {
    if (neu is! List || neu.length < 2) return put(key, neu);
    final text = jsonEncode(element);
    final wert = hinten
        ? "substr(v, 1, length(v) - 1) || ',' || ? || ']'"
        : "'[' || ? || ',' || substr(v, 2)";
    final sql = 'UPDATE $name SET v = $wert WHERE k = ? AND length(v) > 2';
    final txn = boxCollection._activeBatch;
    if (txn == null) {
      final db = await boxCollection._bereit;
      // Keine passende Zeile: lieber alles schreiben als etwas verlieren.
      if (await db.rawUpdate(sql, [text, key]) != 1) return put(key, neu);
    } else {
      txn.rawUpdate(sql, [text, key]);
    }
    final bisher = (_cacheGroesse[key] ?? key.length) - key.length;
    _merken(key, neu, bisher + text.length + 1);
  }

  Future<void> delete(String key, [Batch? txn]) async {
    txn ??= boxCollection._activeBatch;

    if (txn == null) {
      await (await boxCollection._bereit).delete(name, where: 'k = ?', whereArgs: [key]);
    } else {
      txn.delete(name, where: 'k = ?', whereArgs: [key]);
    }

    // Set to null instead remove() so that inside of transactions null is
    // returned.
    _merken(key, null, 0, geloescht: true);
    _quickAccessCachedKeys?.remove(key);
    return;
  }

  Future<void> deleteAll(List<String> keys, [Batch? txn]) async {
    txn ??= boxCollection._activeBatch;

    final placeholder = keys.map((_) => '?').join(',');
    if (txn == null) {
      await (await boxCollection._bereit).delete(
        name,
        where: 'k IN ($placeholder)',
        whereArgs: keys,
      );
    } else {
      txn.delete(name, where: 'k IN ($placeholder)', whereArgs: keys);
    }

    for (final key in keys) {
      _merken(key, null, 0, geloescht: true);
      _quickAccessCachedKeys?.removeAll(keys);
    }
    return;
  }

  void clearQuickAccessCache() {
    _quickAccessCache.clear();
    _quickAccessCachedKeys = null;
    _cacheGroesse.clear();
    _geloescht.clear();
    _cacheZeichen = 0;
  }

  Future<void> clear([Batch? txn]) async {
    txn ??= boxCollection._activeBatch;

    if (txn == null) {
      await (await boxCollection._bereit).delete(name);
    } else {
      txn.delete(name);
    }

    clearQuickAccessCache();
  }
}
