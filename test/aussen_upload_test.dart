// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Upload durch das Betriebssystem (iPhone, 26.12.2026): Auftrag an der Blase,
// Fortsetzen nach einem Neustart, genau eine Nachricht.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:matrix/matrix.dart';

import 'fake_client.dart';

/// Steht fuer URLSession: behaelt Dateien und Ergebnisse ueber den „Neustart“.
class _System implements AussenUpload {
  _System(this.basis);
  final Directory basis;
  final fertig = <String, Uri>{};
  final gestartet = <String>[];
  final erledigteAuftraege = <String>[];
  bool moeglich = true;
  Object? fehler;
  Completer<void>? halt;

  @override
  Future<String> ordner(
    String kennung, {
    required String raum,
    required String txid,
    required String nutzer,
  }) async {
    if (!moeglich) throw const AussenUploadNichtMoeglich('kein Platz');
    return (await Directory('${basis.path}/$kennung').create()).path;
  }

  @override
  Future<bool> bereit(String kennung, int laenge) async =>
      fertig.containsKey(kennung) ||
      await File('${basis.path}/$kennung/${AussenUpload.dateiName}').exists();

  @override
  Future<Uri> hochladen(
    String kennung, {
    required Uri ziel,
    required String bearer,
    required String contentType,
    required int laenge,
    void Function(int sent, int total)? onProgress,
    bool Function()? abgebrochen,
  }) async {
    final schon = fertig[kennung];
    if (schon != null) return schon;
    gestartet.add(kennung);
    expect(ziel.path, endsWith('_matrix/media/v3/upload'));
    final warten = halt;
    while (warten != null && !warten.isCompleted) {
      if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final f = fehler;
    if (f != null) throw f;
    onProgress?.call(laenge, laenge);
    return fertig[kennung] = Uri.parse('mxc://s/$kennung');
  }

  @override
  Future<void> erledigt(String kennung) async {
    erledigteAuftraege.add(kennung);
    fertig.remove(kennung);
    final o = Directory('${basis.path}/$kennung');
    if (await o.exists()) await o.delete(recursive: true);
  }
}

/// Haelt beim Vorschaubild an.
class _LangsamesBild extends MatrixImageFile {
  _LangsamesBild(this.begonnen, this.weiter)
    : super(bytes: Uint8List.fromList([1, 2, 3]), name: 'file.jpeg');
  final Completer<void> begonnen;
  final Completer<void> weiter;

  @override
  Future<MatrixImageFile?> generateThumbnail({
    int dimension = Client.defaultThumbnailSize,
    Future<MatrixImageFileResizedResponse?> Function(
      MatrixImageFileResizeArguments,
    )?
    customImageResizer,
    NativeImplementations nativeImplementations = NativeImplementations.dummy,
  }) async {
    begonnen.complete();
    await weiter.future;
    return null;
  }
}

void main() {
  late Client client;
  late Room raum;
  late _System system;

  Future<String?> senden(
    String txid, {
    Future<void> Function()? vorEreignis,
    MatrixImageFile? bild,
  }) => raum.sendFileEventStream(
    name: 'film.mp4',
    laenge: 4,
    oeffnen: () => Stream.value([1, 2, 3, 4]),
    txid: txid,
    thumbnail: bild,
    extraContent: {'zusatz': 'ja'},
    vorEreignis: vorEreignis,
  );

  Iterable<String> sendungen(String txid) => FakeMatrixApi
      .calledEndpoints
      .entries
      .where((e) => e.key.contains('/send/') && e.key.endsWith(txid))
      .expand((e) => e.value.map((v) => v.toString()));

  Future<UploadAuftrag?> auftrag(String txid) async => UploadAuftrag.aus(
    (await client.database.getEventById(
      txid,
      raum,
    ))?.unsigned?[UploadAuftrag.feld],
  );

  setUp(() async {
    client = await getClient();
    raum = client.getRoomById('!726s6s6q:example.com') ?? client.rooms.first;
    // Der Raum der Attrappe ist verschluesselt; hier zaehlt der Ablauf.
    raum = Room(id: '!1234:fakeServer.notExisting', client: client);
    client.rooms.add(raum);
    system = _System(await Directory.systemTemp.createTemp('ae-aussen-'));
    client.aussenUpload = system;
    FakeMatrixApi.calledEndpoints.clear();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
    await system.basis.delete(recursive: true);
  });

  test('Normalfall: ein Upload, eine Nachricht, danach abgeraeumt', () async {
    expect(await senden('a1'), isNotNull);
    expect(system.gestartet, hasLength(1));
    expect(sendungen('a1'), hasLength(1));
    final inhalt = sendungen('a1').single;
    expect(inhalt, contains('mxc://s/${system.gestartet.single}'));
    expect(inhalt, contains('zusatz'));
    expect(system.erledigteAuftraege, system.gestartet);
    expect(system.basis.listSync(), isEmpty);
  });

  test('Neustart waehrend des Uploads: fortsetzen sendet genau einmal, mit '
      'Vorschaubild und Zusatz, ohne neue Datei', () async {
    system.halt = Completer();
    // „Beendet“: Der erste Lauf kommt nie zurueck.
    unawaited(
      senden(
        'b1',
        bild: MatrixImageFile(
          bytes: Uint8List.fromList([9]),
          name: 'file.jpeg',
          width: 3,
          height: 2,
        ),
      ).then((_) {}, onError: (_) {}),
    );
    while (system.gestartet.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final a = await auftrag('b1');
    expect(a!.vorschau['thumbnail_url'], isNotNull);
    final neu = Room(id: raum.id, client: client);
    system.halt = null;
    system.fertig[a.kennung] = Uri.parse('mxc://s/vomSystem');
    expect(await neu.uploadFortsetzen('b1'), isNotNull);
    expect(sendungen('b1'), hasLength(1));
    expect(sendungen('b1').single, contains('mxc://s/vomSystem'));
    expect(sendungen('b1').single, contains('thumbnail_url'));
    expect(sendungen('b1').single, contains('zusatz'));
    expect(system.gestartet, hasLength(1));
    // Ein zweites Mal gibt es nichts mehr zu tun.
    expect(await neu.uploadFortsetzen('b1'), isNull);
    expect(sendungen('b1'), hasLength(1));
  });

  test('Netzfehler: rot, der naechste Versuch nimmt dieselbe Datei', () async {
    system.fehler = const SocketException('weg');
    await expectLater(senden('c1'), throwsA(isA<SocketException>()));
    expect(
      (await client.database.getEventById('c1', raum))!.status,
      EventStatus.error,
    );
    final vorher = await auftrag('c1');
    system.fehler = null;
    expect(await senden('c1'), isNotNull);
    expect(system.gestartet, [vorher!.kennung, vorher.kennung]);
    expect(sendungen('c1'), hasLength(1));
  });

  test('Weg nicht moeglich: Upload in der App wie bisher', () async {
    system.moeglich = false;
    client.homeserver = Uri.parse('https://fakeserver.notexisting');
    await senden('d1').then((_) {}, onError: (_) {});
    expect(system.gestartet, isEmpty);
    expect(await auftrag('d1'), isNull);
  });

  test('Geloescht waehrend des Uploads: nichts gesendet, abgeraeumt', () async {
    system.halt = Completer();
    final lauf = senden('e1');
    while (system.gestartet.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await (await client.database.getEventById('e1', raum))!.cancelSend();
    expect(await lauf, isNull);
    expect(sendungen('e1'), isEmpty);
    expect(await client.database.getEventById('e1', raum), isNull);
    expect(system.erledigteAuftraege, contains(system.gestartet.single));
  });

  test('Rote Blase nach einem Neustart geloescht: Auftrag weg, Fortsetzen '
      'sendet nichts', () async {
    system.fehler = const SocketException('weg');
    await expectLater(senden('f1'), throwsA(anything));
    final kennung = (await auftrag('f1'))!.kennung;
    await (await client.database.getEventById('f1', raum))!.cancelSend();
    expect(system.erledigteAuftraege, contains(kennung));
    system.fehler = null;
    expect(await raum.uploadFortsetzen('f1'), isNull);
    expect(sendungen('f1'), isEmpty);
  });

  test('vorEreignis: Texte gehen hinaus, waehrend die Datei wartet; Loeschen '
      'im Warten sendet nichts', () async {
    final frei = Completer<void>();
    final wartet = Completer<void>();
    final lauf = senden(
      'g1',
      vorEreignis: () {
        wartet.complete();
        return frei.future;
      },
    );
    await wartet.future;
    expect(await raum.sendTextEvent('hallo', txid: 'g2'), isNotNull);
    expect(sendungen('g1'), isEmpty);
    await (await client.database.getEventById('g1', raum))!.cancelSend();
    frei.complete();
    expect(await lauf, isNull);
    expect(sendungen('g1'), isEmpty);
  });

  test('Zweiter Versand derselben Transaktion waehrend des ersten', () async {
    system.halt = Completer();
    final erster = senden('h1');
    while (system.gestartet.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await senden('h1'), isNull);
    expect(await raum.uploadFortsetzen('h1'), isNull);
    system.halt!.complete();
    expect(await erster, isNotNull);
    expect(sendungen('h1'), hasLength(1));
  });

  test('Bild geloescht, waehrend das Vorschaubild entsteht: nichts geladen, '
      'nichts gesendet, bleibt weg', () async {
    final begonnen = Completer<void>();
    final weiter = Completer<void>();
    final lauf = raum.sendFileEvent(
      _LangsamesBild(begonnen, weiter),
      txid: 'i1',
    );
    await begonnen.future;
    await (await client.database.getEventById('i1', raum))!.cancelSend();
    weiter.complete();
    expect(await lauf, isNull);
    expect(sendungen('i1'), isEmpty);
    expect(
      FakeMatrixApi.calledEndpoints.keys.where((k) => k.contains('/upload')),
      isEmpty,
    );
    expect(await client.database.getEventById('i1', raum), isNull);
    expect(raum.uploadLaeuft('i1'), isFalse);
  });

  test('Bild ohne Loeschen: geht wie bisher hinaus', () async {
    final lauf = raum.sendFileEvent(
      _LangsamesBild(Completer(), Completer()..complete()),
      txid: 'i2',
    );
    expect(await lauf, isNotNull);
    expect(sendungen('i2'), hasLength(1));
    expect(raum.uploadLaeuft('i2'), isFalse);
  });

  test('Strom-Weg: geloescht, sobald der Platzhalter erscheint', () async {
    var getroffen = false;
    final abo = client.onTimelineEvent.stream
        .where((e) => e.eventId == 'k1')
        .listen((_) => getroffen |= raum.uploadAbbrechen('k1'));
    expect(await senden('k1'), isNull);
    await abo.cancel();
    expect(getroffen, isTrue);
    expect(sendungen('k1'), isEmpty);
    expect(system.gestartet, isEmpty);
    expect(raum.uploadLaeuft('k1'), isFalse);
  });

  test('UploadAuftrag: hin und zurueck, Unvollstaendiges ist keiner', () {
    final a = UploadAuftrag(
      kennung: 'k',
      laenge: 5,
      mime: 'video/mp4',
      meta: const VerschluesselungsMeta(k: 'a', iv: 'b', sha256: 'c'),
      wurzel: r'$w',
    );
    final b = UploadAuftrag.aus(a.toJson())!;
    expect(b.toJson(), a.toJson());
    expect(b.dateiBlock(Uri.parse('mxc://s/x'))['file'], isA<Map>());
    expect(UploadAuftrag.aus({'kennung': 'k'}), isNull);
    expect(UploadAuftrag.aus({...a.toJson(), 'meta': {}}), isNull);
  });
}
