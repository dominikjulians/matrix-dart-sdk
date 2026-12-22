// SPDX-FileCopyrightText: 2019-Present Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

/// Exception thrown on Client initialization. This object might contain
/// enough information to restore the session or to decide if you need to
/// logout the session or clear the database.
class ClientInitException implements Exception {
  final Object originalException;
  final Uri? homeserver;
  final String? accessToken;
  final String? userId;
  final String? deviceId;
  final String? deviceName;
  final String? olmAccount;

  /// `true`, wenn `init()` an einer gespeicherten Sitzung scheiterte und die
  /// Datenbank deshalb NICHT geleert wurde (22.12.2026): Konto, Olm-Konto und
  /// Raumschlüssel liegen unverändert in der Datenbank, nur der
  /// Arbeitsspeicher des Clients ist zurückgesetzt — `init()` darf erneut
  /// gerufen werden. `false` nach einer gescheiterten frischen Anmeldung
  /// (`newToken`); dort wurde wie bisher `clear()` gerufen.
  final bool datenbankErhalten;

  ClientInitException(
    this.originalException, {
    this.homeserver,
    this.accessToken,
    this.userId,
    this.deviceId,
    this.deviceName,
    this.olmAccount,
    this.datenbankErhalten = false,
  });

  @override
  String toString() => originalException.toString();
}

class ClientInitPreconditionError implements Exception {
  final String cause;

  ClientInitPreconditionError(this.cause);

  @override
  String toString() => 'Client Init Precondition Error: $cause';
}
