import 'dart:typed_data';

/// One stored coordinate of a derived path: the sequence of the fix it stands
/// for and, unless the path keeps recorded coordinates, where it lies.
typedef DerivedPathFix = ({int sequence, double? latitude, double? longitude});

/// Packs a stretch of a derived path into one value: each fix as the
/// difference from the one before it. About ten bytes a fix, against 230 for
/// a row of its own.
///
/// Coordinates are kept to a billionth of a degree, 0.1 mm on the ground.
abstract final class DerivedPathCodec {
  static const int _withCoordinates = 1;
  static const int _sequencesOnly = 2;
  static const double _unitsPerDegree = 1e9;

  /// [fixes] in rising sequence order, all with coordinates or all without.
  static Uint8List encode(List<DerivedPathFix> fixes) {
    final coordinates = fixes.isNotEmpty && fixes.first.latitude != null;
    final out = BytesBuilder(copy: false)
      ..addByte(coordinates ? _withCoordinates : _sequencesOnly);
    var sequence = 0;
    var latitude = 0;
    var longitude = 0;
    for (final fix in fixes) {
      if (fix.sequence <= sequence && sequence != 0) {
        throw ArgumentError('Fixes must be in rising sequence order.');
      }
      _write(out, fix.sequence - sequence);
      sequence = fix.sequence;
      if (!coordinates) continue;
      final nextLatitude = (fix.latitude! * _unitsPerDegree).round();
      final nextLongitude = (fix.longitude! * _unitsPerDegree).round();
      _write(out, nextLatitude - latitude);
      _write(out, nextLongitude - longitude);
      latitude = nextLatitude;
      longitude = nextLongitude;
    }
    return out.takeBytes();
  }

  /// The fixes [bytes] packs. Throws a [FormatException] on anything else.
  static List<DerivedPathFix> decode(Uint8List bytes) {
    if (bytes.isEmpty) throw const FormatException('Empty derived path.');
    final format = bytes[0];
    if (format != _withCoordinates && format != _sequencesOnly) {
      throw FormatException('Unknown derived path format $format.');
    }
    final fixes = <DerivedPathFix>[];
    var offset = 1;
    int read() {
      var value = 0;
      var shift = 0;
      while (true) {
        if (offset >= bytes.length || shift > 63) {
          throw const FormatException('Cut-off derived path.');
        }
        final byte = bytes[offset++];
        value |= (byte & 0x7f) << shift;
        if (byte & 0x80 == 0) break;
        shift += 7;
      }
      return (value >>> 1) ^ -(value & 1);
    }

    var sequence = 0;
    var latitude = 0;
    var longitude = 0;
    while (offset < bytes.length) {
      sequence += read();
      if (format == _sequencesOnly) {
        fixes.add((sequence: sequence, latitude: null, longitude: null));
        continue;
      }
      latitude += read();
      longitude += read();
      fixes.add((
        sequence: sequence,
        latitude: latitude / _unitsPerDegree,
        longitude: longitude / _unitsPerDegree,
      ));
    }
    return fixes;
  }

  static void _write(BytesBuilder out, int delta) {
    var value = (delta << 1) ^ (delta >> 63);
    while (value & ~0x7f != 0) {
      out.addByte(value & 0x7f | 0x80);
      value = value >>> 7;
    }
    out.addByte(value);
  }
}
