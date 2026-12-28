import 'package:fl_clash/common/constant.dart';
import 'package:flutter/services.dart';

Future<bool> loginIosTailnet({
  required String hostname,
  required String controlURL,
  required String authKey,
}) async {
  const channel = MethodChannel('$packageName/ios_core');
  try {
    return await channel.invokeMethod<bool>('loginTailnet', {
          'hostname': hostname,
          'controlURL': controlURL,
          'authKey': authKey,
        }) ==
        true;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
