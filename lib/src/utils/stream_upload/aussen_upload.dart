// SPDX-FileCopyrightText: 2026 Dominik Julian Wittkowski
//
// SPDX-License-Identifier: AGPL-3.0-or-later

/// Upload, den das Betriebssystem uebernimmt (iPhone: `URLSession` im
/// Hintergrund) — er laeuft weiter, wenn die App angehalten oder beendet
/// wird (26.12.2026: ein Video riss ab, sobald das iPhone gesperrt war).
///
/// Ablauf in `Room.sendFileEventStream`, wenn `Client.aussenUpload` gesetzt
/// ist:
///   1. Die Datei wird (in verschluesselten Raeumen als Chiffrat) in den
///      Ordner des Auftrags geschrieben, den [AussenUpload.ordner] liefert.
///   2. Schluessel und Angaben stehen als [UploadAuftrag] in `unsigned` des
///      eigenen Platzhalters — in der Datenbank der App, nie in einer Datei
///      und nie in einer Anfrage.
///   3. [AussenUpload.hochladen] laedt unter der Kennung des Auftrags.
///      Derselbe Aufruf nach einem Neustart haengt sich an den laufenden
///      Upload oder liefert das gemerkte Ergebnis.
///   4. Danach geht das Ereignis unter der alten Transaktions-ID hinaus —
///      der Server stellt es deshalb hoechstens einmal zu.
library;

import '../crypto/strom_verschluesselung.dart';

/// Der Weg steht gerade nicht zur Verfuegung (kein Platz, System lehnt ab):
/// Der Upload laeuft dann in der App wie bisher.
class AussenUploadNichtMoeglich implements Exception {
  const AussenUploadNichtMoeglich(this.grund);
  final Object? grund;
  @override
  String toString() => 'AussenUploadNichtMoeglich: $grund';
}

abstract class AussenUpload {
  /// Name der Datei im Ordner des Auftrags.
  static const String dateiName = 'daten';

  /// Legt den Ordner zu [kennung] an und liefert seinen Pfad. [raum],
  /// [txid] und [nutzer] finden den Auftrag nach einem Neustart wieder.
  /// Wirft [AussenUploadNichtMoeglich].
  Future<String> ordner(
    String kennung, {
    required String raum,
    required String txid,
    required String nutzer,
  });

  /// Liegt die Datei des Auftrags noch vollstaendig da (oder ist sie schon
  /// hochgeladen)?
  Future<bool> bereit(String kennung, int laenge);

  /// Laedt die Datei des Auftrags per `POST` nach [ziel] und liefert die
  /// Adresse. Wiederholbar: laufender Upload und fertiges Ergebnis werden
  /// uebernommen, nie doppelt geladen. Wirft [AussenUploadNichtMoeglich],
  /// `UploadAbgebrochen`, `MatrixException` oder einen Netzfehler.
  Future<Uri> hochladen(
    String kennung, {
    required Uri ziel,
    required String bearer,
    required String contentType,
    required int laenge,
    void Function(int sent, int total)? onProgress,
    bool Function()? abgebrochen,
  });

  /// Gesendet, verworfen oder ersetzt: Upload abbrechen, Ordner loeschen.
  Future<void> erledigt(String kennung);
}

/// Was nach dem Upload noch fehlt, um das Ereignis zu senden.
class UploadAuftrag {
  UploadAuftrag({
    required this.kennung,
    required this.laenge,
    required this.mime,
    this.meta,
    this.vorschau = const {},
    this.wurzel,
    this.letztes,
  });

  /// Schluessel in `unsigned` des Platzhalters.
  static const String feld = 'com.agentecosystem.upload_auftrag';

  final String kennung;
  final int laenge;
  final String mime;

  /// `null`: unverschluesselter Raum.
  final VerschluesselungsMeta? meta;

  /// Felder fuer `info` zum schon hochgeladenen Vorschaubild.
  Map<String, Object?> vorschau;

  /// Thread des Ereignisses.
  final String? wurzel;
  final String? letztes;

  Map<String, Object?> toJson() => {
    'kennung': kennung,
    'laenge': laenge,
    'mime': mime,
    if (meta != null) 'meta': {'k': meta!.k, 'iv': meta!.iv, 'h': meta!.sha256},
    if (vorschau.isNotEmpty) 'vorschau': vorschau,
    'wurzel': ?wurzel,
    'letztes': ?letztes,
  };

  /// `null`, wenn [json] kein vollstaendiger Auftrag ist.
  static UploadAuftrag? aus(Object? json) {
    if (json is! Map) return null;
    final kennung = json['kennung'], laenge = json['laenge'];
    final mime = json['mime'], meta = json['meta'];
    if (kennung is! String || laenge is! int || mime is! String) return null;
    VerschluesselungsMeta? werte;
    if (meta != null) {
      if (meta is! Map) return null;
      final k = meta['k'], iv = meta['iv'], h = meta['h'];
      if (k is! String || iv is! String || h is! String) return null;
      werte = VerschluesselungsMeta(k: k, iv: iv, sha256: h);
    }
    final vorschau = json['vorschau'];
    final wurzel = json['wurzel'], letztes = json['letztes'];
    return UploadAuftrag(
      kennung: kennung,
      laenge: laenge,
      mime: mime,
      meta: werte,
      vorschau: vorschau is Map ? vorschau.cast<String, Object?>() : const {},
      wurzel: wurzel is String ? wurzel : null,
      letztes: letztes is String ? letztes : null,
    );
  }

  /// `file`- bzw. `url`-Block des Ereignisses zur Adresse [mxc].
  Map<String, Object?> dateiBlock(Uri mxc) => meta == null
      ? {'url': mxc.toString()}
      : {
          'file': {
            'url': mxc.toString(),
            'mimetype': mime,
            'v': 'v2',
            'key': {
              'alg': 'A256CTR',
              'ext': true,
              'k': meta!.k,
              'key_ops': ['encrypt', 'decrypt'],
              'kty': 'oct',
            },
            'iv': meta!.iv,
            'hashes': {'sha256': meta!.sha256},
          },
        };
}
