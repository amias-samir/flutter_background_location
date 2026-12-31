import 'package:flutter/services.dart';

const _channel = MethodChannel('tracking_example/share');

/// Opens the iPhone's share sheet for exported files, to send them or save
/// them elsewhere. Android saves exports to Downloads, where every app finds
/// them.
Future<void> shareExportedFiles(List<String> paths) =>
    _channel.invokeMethod<void>('share', paths);
