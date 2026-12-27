import 'package:matrix/matrix.dart';
import 'package:matrix/src/utils/queued_to_device_event.dart';

/// Opens a database whose next read of the to_device queue can be held back.
Future<HaltbareDatenbank> oeffneHaltbareDatenbank(String name) async {
  final datenbank = HaltbareDatenbank(name);
  await datenbank.open();
  return datenbank;
}

class HaltbareDatenbank extends MatrixSdkDatabase {
  HaltbareDatenbank(super.name) : super.buildWithoutOpen();

  Future<void>? halt;

  @override
  Future<List<QueuedToDeviceEvent>> getToDeviceEventQueue() async {
    final gelesen = await super.getToDeviceEventQueue();
    final warten = halt;
    halt = null;
    if (warten != null) await warten;
    return gelesen;
  }
}
