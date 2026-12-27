// Runs on the VM (SQLite) and with `--platform chrome` (IndexedDB).
import 'dart:async';

import 'package:matrix/fake_matrix_api.dart';
import 'package:matrix/matrix.dart';
import 'package:test/test.dart';

import 'hilfen/warteschlange_datenbank_io.dart'
    if (dart.library.js_interop) 'hilfen/warteschlange_datenbank_web.dart';

void main() {
  var nummer = 0;
  String name() =>
      'to_device_queue_${DateTime.now().millisecondsSinceEpoch}_${nummer++}';

  test('events of the same millisecond are all kept', () async {
    final database = await oeffneHaltbareDatenbank(name());
    final ids = await Future.wait([
      for (var i = 0; i < 200; i++)
        database.insertIntoToDeviceQueue('m.test', 'txn$i', '{"n":$i}'),
    ]);
    expect(ids.toSet().length, 200);
    final queue = await database.getToDeviceEventQueue();
    expect(queue.map((event) => event.content['n']), [
      for (var i = 0; i < 200; i++) i,
    ]);
    for (final event in queue) {
      await database.deleteFromToDeviceQueue(event.id);
    }
    expect(await database.getToDeviceEventQueue(), isEmpty);
    await database.close();
  });

  test('an event queued while the empty queue is read is sent later', () async {
    final database = await oeffneHaltbareDatenbank(name());
    final client = Client(
      'to_device_queue',
      httpClient: FakeMatrixApi(),
      database: database,
    );
    FakeMatrixApi.client = client;
    await client.checkHomeserver(
      Uri.parse('https://fakeserver.notexisting'),
      checkWellKnown: false,
    );
    client.bearerToken = 'abcd';
    const messages = {
      '@fox:example.org': {
        '*': {'fox': 'hole'},
      },
    };

    // The queue is read while it is still empty, the answer is held back.
    final halt = Completer<void>();
    database.halt = halt.future;
    final reading = client.processToDeviceQueue();
    await Future.delayed(const Duration(milliseconds: 50));

    FakeMatrixApi.failToDevice = true;
    await expectLater(
      client.sendToDevice('foxies', 'while_reading', messages),
      throwsA(anything),
    );
    FakeMatrixApi.failToDevice = false;
    halt.complete();
    await reading;
    expect((await database.getToDeviceEventQueue()).length, 1);

    await client.processToDeviceQueue();
    expect(await database.getToDeviceEventQueue(), isEmpty);
    await client.dispose(closeDatabase: true);
  });
}
