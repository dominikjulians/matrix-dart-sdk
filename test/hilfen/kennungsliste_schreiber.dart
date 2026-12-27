// SPDX-FileCopyrightText: 2026 Dominik Julian Wittkowski
//
// SPDX-License-Identifier: AGPL-3.0-or-later

// Eigener Prozess für `kennungsliste_test.dart`: schreibt Ereignisse, bis er
// von außen hart beendet wird. Meldet jede Nummer erst nach dem Abschluss.

import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:matrix/matrix.dart';

Future<void> main(List<String> args) async {
  final db = await MatrixSdkDatabase.init(
    'schreiber',
    database: await databaseFactoryFfi.openDatabase(args[0]),
    sqfliteFactory: databaseFactoryFfi,
  );
  final client = Client('schreiber', database: db);
  for (var i = int.parse(args[1]); ; i++) {
    // Zwei je Transaktion: Beide müssen da sein oder keines.
    await db.transaction(() async {
      for (final n in [i * 2, i * 2 + 1]) {
        await db.storeEventUpdate(
          '!r:x',
          MatrixEvent.fromJson({
            'type': 'm.room.message',
            'origin_server_ts': n,
            'content': {'body': '$n'},
            'event_id': '\$e$n',
            'sender': '@a:x',
          }),
          EventUpdateType.timeline,
          client,
        );
      }
    });
    stdout.writeln(i);
  }
}
