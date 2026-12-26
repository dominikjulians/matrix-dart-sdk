// SPDX-FileCopyrightText: 2026 Dominik Julian Wittkowski
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../matrix_api_lite/generated/api.dart';
import '../../../matrix_api_lite/model/matrix_exception.dart';
import '../crypto/strom_verschluesselung.dart';
import 'gestreamter_upload.dart';

/// dart:io-Weg: Verschluesselung in eine temporaere Datei, Upload von dort.
/// Speicherbedarf bleibt bei einem Teilstueck (4 MiB) plus HTTP-Puffer.
///
/// Der Upload laeuft direkt ueber [HttpClient] (nicht ueber package:http):
///   * Jedes Stueck wird mit `flush()` an das Betriebssystem uebergeben,
///     bevor das naechste gelesen wird. Der Fortschritt zaehlt also wirklich
///     gesendete Bytes — nicht, wie schnell die Datei von der Platte kommt
///     (Kunde 15.09.2026: „329,7 MB von 329,7 MB" nach Sekunden, danach
///     minutenlang nur „Hochladen" ueber eine 7-Mbit-Leitung).
///   * Es gibt KEINE Gesamtzeitgrenze; nur [stille] ohne angenommenes Byte
///     beendet den Upload mit [UploadStille]. Der `FixedTimeoutHttpClient`
///     des SDK (35 s auf die Antwort) und `sendTimelineEventTimeout` greifen
///     hier nicht.
Future<GestreamterUploadErgebnis> gestreamtHochladen(
  Api api, {
  required Stream<List<int>> Function() oeffnen,
  required int laenge,
  required bool verschluesseln,
  String? filename,
  String? contentType,
  void Function(int sent, int total)? onProgress,
  bool Function()? abgebrochen,
  Duration stille = stilleGrenze,
}) async {
  if (!verschluesseln) {
    final mxc = await hochladenIo(
      api,
      oeffnen: oeffnen,
      laenge: laenge,
      filename: filename,
      contentType: contentType ?? 'application/octet-stream',
      onProgress: onProgress,
      abgebrochen: abgebrochen,
      stille: stille,
    );
    return GestreamterUploadErgebnis(mxc: mxc);
  }

  final ordner = await Directory.systemTemp.createTemp('ae-upload-');
  final ziel = File('${ordner.path}${Platform.pathSeparator}crypt');
  try {
    final meta = await uploadDateiSchreiben(
      ziel.path,
      oeffnen: oeffnen,
      laenge: laenge,
      verschluesseln: true,
      abgebrochen: abgebrochen,
    );
    final mxc = await hochladenIo(
      api,
      oeffnen: ziel.openRead,
      laenge: laenge,
      filename: 'crypt',
      contentType: 'application/octet-stream',
      onProgress: onProgress,
      abgebrochen: abgebrochen,
      stille: stille,
    );
    return GestreamterUploadErgebnis(mxc: mxc, verschluesselung: meta);
  } finally {
    try {
      await ordner.delete(recursive: true);
    } catch (_) {
      // Ein Rest im Temp-Ordner ist aergerlich, aber kein Fehler des Uploads.
    }
  }
}

/// Schreibt die Datei [oeffnen] nach [pfad], auf Wunsch verschluesselt, und
/// liefert dann die Werte fuer den `file`-Block.
Future<VerschluesselungsMeta?> uploadDateiSchreiben(
  String pfad, {
  required Stream<List<int>> Function() oeffnen,
  required int laenge,
  required bool verschluesseln,
  bool Function()? abgebrochen,
}) async {
  final ziel = File(pfad);
  final strom = verschluesseln ? StromVerschluesselung() : null;
  final klartext = _abbrechbar(oeffnen(), abgebrochen);
  final senke = ziel.openWrite();
  try {
    await senke.addStream(strom?.verschluesseln(klartext) ?? klartext);
    await senke.flush();
  } catch (e) {
    // Ein Fehler im Strom schliesst die Senke bereits mit Fehler; das
    // zweite close() darf den ersten Grund nicht verdecken.
    try {
      await senke.close();
    } catch (_) {}
    rethrow;
  }
  await senke.close();
  final geschrieben = await ziel.length();
  // Das Chiffrat ist genauso lang wie der Klartext (CTR-Modus) — eine
  // Abweichung hiesse: Schreiben unvollstaendig, nicht hochladen.
  if (geschrieben != laenge) {
    throw StateError(
      'Chiffrat $geschrieben Byte, Klartext $laenge Byte — Verschluesselung unvollstaendig',
    );
  }
  return strom?.meta;
}

/// Wartezeit fuer den Verbindungsaufbau (Kopfzeilen sind noch nicht
/// unterwegs — hier ist eine feste Grenze richtig).
const Duration _verbindungsAufbau = Duration(seconds: 35);

/// Abstand, in dem waehrend eines wartenden `flush()` Abbruch und Stille
/// geprueft werden.
const Duration _pruefTakt = Duration(seconds: 1);

/// Laedt einen Bytestrom bekannter Laenge per `POST /_matrix/media/v3/upload`
/// hoch. Oeffentlich nur fuer Tests und Sonderfaelle; der normale Weg ist
/// [gestreamtHochladen].
Future<Uri> hochladenIo(
  Api api, {
  required Stream<List<int>> Function() oeffnen,
  required int laenge,
  required String contentType,
  String? filename,
  void Function(int sent, int total)? onProgress,
  bool Function()? abgebrochen,
  Duration stille = stilleGrenze,
  Duration antwort = antwortGrenze,
  Duration nachNetzwechsel = stilleNachNetzwechsel,
  Future<Set<String>?> Function() adressen = geraeteAdressen,
  HttpClient? httpClient,
}) async {
  final ziel = api.resolveApiUri(
    Uri(
      path: '_matrix/media/v3/upload',
      queryParameters: {'filename': ?filename},
    ),
  );
  final client = httpClient ?? HttpClient();
  final eigenerClient = httpClient == null;
  try {
    if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
    final netz = _NetzWache(await adressen(), adressen, nachNetzwechsel);
    final anfrage = await client.postUrl(ziel).timeout(_verbindungsAufbau);
    anfrage.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${api.bearerToken!}',
    );
    anfrage.headers.set(HttpHeaders.contentTypeHeader, contentType);
    anfrage.contentLength = laenge;
    anfrage.persistentConnection = false;

    var gesendet = 0;
    onProgress?.call(0, laenge);
    try {
      await for (final stueck in oeffnen()) {
        if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
        anfrage.add(stueck);
        await _flushMitWache(
          anfrage,
          gesendet: gesendet,
          gesamt: laenge,
          abgebrochen: abgebrochen,
          stille: stille,
          netz: netz,
        );
        gesendet += stueck.length;
        onProgress?.call(gesendet, laenge);
      }
    } catch (e) {
      anfrage.abort(e);
      rethrow;
    }

    // Kopfzeilen der Antwort: Der Server hat alles, darf aber noch pruefen
    // (Hash, Speicher). Auch hier nur die Stille-Grenze.
    final HttpClientResponse kopf;
    try {
      kopf = await _antwortMitWache(
        anfrage.close(),
        gesendet: gesendet,
        gesamt: laenge,
        abgebrochen: abgebrochen,
        grenze: antwort,
        netz: netz,
      );
    } catch (e) {
      anfrage.abort(e);
      rethrow;
    }
    final koerper = await kopf
        .transform(utf8.decoder)
        .join()
        .timeout(stille, onTimeout: () => '');
    if (kopf.statusCode != 200) {
      try {
        throw MatrixException.fromJson(
          (jsonDecode(koerper) as Map).cast<String, Object?>(),
        );
      } on MatrixException {
        rethrow;
      } catch (_) {
        throw Exception('http error response (${kopf.statusCode})');
      }
    }
    final json = jsonDecode(koerper);
    final uri = json is Map ? json['content_uri'] : null;
    if (uri is String && uri.startsWith('mxc://')) return Uri.parse(uri);
    throw Exception('Antwort ohne mxc-Adresse: $koerper');
  } finally {
    if (eigenerClient) client.close();
  }
}

/// Wartet, bis das Betriebssystem alle gepufferten Bytes angenommen hat.
/// Prueft dabei im Takt, ob der Aufrufer abgebrochen hat oder die Leitung
/// [stille] lang nichts angenommen hat.
Future<void> _flushMitWache(
  HttpClientRequest anfrage, {
  required int gesendet,
  required int gesamt,
  required bool Function()? abgebrochen,
  required Duration stille,
  required _NetzWache netz,
}) async {
  final fertig = anfrage.flush();
  final uhr = Stopwatch()..start();
  while (true) {
    try {
      await fertig.timeout(_pruefTakt);
      return;
    } on TimeoutException {
      if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
      final grenze = await netz.grenze(stille, uhr.elapsed);
      if (uhr.elapsed >= grenze) throw UploadStille(gesendet, gesamt, grenze);
    }
  }
}

/// Wartet auf die Kopfzeilen der Antwort; Abbruch und Netzwechsel wirken
/// auch hier.
Future<HttpClientResponse> _antwortMitWache(
  Future<HttpClientResponse> antwort, {
  required int gesendet,
  required int gesamt,
  required bool Function()? abgebrochen,
  required Duration grenze,
  required _NetzWache netz,
}) async {
  final uhr = Stopwatch()..start();
  while (true) {
    try {
      return await antwort.timeout(_pruefTakt);
    } on TimeoutException {
      if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
      // Ohne messbaren Fortschritt: nach einem Netzwechsel dreimal so lange
      // wie beim Senden, denn ueber eine noch lebende Leitung laeuft gerade
      // vielleicht der Rest des Sendepuffers.
      final jetzt = await netz.grenze(grenze, uhr.elapsed, faktor: 3);
      if (uhr.elapsed >= jetzt) throw UploadStille(gesendet, gesamt, jetzt);
    }
  }
}

/// Die Adressen des Geraets (`Schnittstelle/Adresse`, ohne Loopback und
/// verbindungslokale) — nur zum Vergleich im Arbeitsspeicher. `null`: nicht
/// ermittelbar, dann gilt allein die gewoehnliche Stille-Grenze.
Future<Set<String>?> geraeteAdressen() async {
  try {
    final alle = await NetworkInterface.list().timeout(_pruefTakt);
    return {
      for (final s in alle)
        for (final a in s.addresses) '${s.name}/${a.address}',
    };
  } catch (_) {
    return null;
  }
}

/// Verkuerzt die Stille-Grenze, sobald eine Adresse vom Beginn des Uploads
/// verschwunden ist. Eine nur HINZUGEKOMMENE Adresse zaehlt nicht: Die alte
/// Verbindung lebt dann weiter.
class _NetzWache {
  _NetzWache(this._anfang, this._adressen, this._kurz);
  final Set<String>? _anfang;
  final Future<Set<String>?> Function() _adressen;
  final Duration _kurz;
  bool _gewechselt = false;

  Future<Duration> grenze(
    Duration sonst,
    Duration steht, {
    int faktor = 1,
  }) async {
    final kurz = _kurz * faktor;
    if (kurz >= sonst) return sonst;
    // Erst fragen, wenn die Antwort etwas aendern kann.
    if (!_gewechselt && steht >= kurz && _anfang != null) {
      final jetzt = await _adressen();
      _gewechselt = jetzt != null && !jetzt.containsAll(_anfang);
    }
    return _gewechselt ? kurz : sonst;
  }
}

/// Bricht den Klartext-Strom ab, sobald der Aufrufer es verlangt — auch die
/// Verschluesselung in die Temp-Datei soll nicht bis zum Ende laufen.
Stream<List<int>> _abbrechbar(
  Stream<List<int>> quelle,
  bool Function()? abgebrochen,
) async* {
  await for (final teil in quelle) {
    if (abgebrochen?.call() == true) throw const UploadAbgebrochen();
    yield teil;
  }
}
