import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Reads the rows of a SQLite file page by page, without its table of
/// contents.
///
/// SQLite reaches a row from the top of its table. When one of the few pages
/// up there is damaged, it finds none of the rows below, although their pages
/// are fine. This reader looks at each page by itself instead. It knows
/// neither the table nor the column names of a row; the caller tells from its
/// values.
///
/// Pages SQLite has marked as free are left out: they hold deleted rows.
/// https://www.sqlite.org/fileformat2.html
final class DamagedPageReader {
  DamagedPageReader._(this._file, this._pageSize, this._usable, this.pageCount);

  final RandomAccessFile _file;
  final int _pageSize;

  /// Bytes of a page SQLite uses.
  final int _usable;
  final int pageCount;
  late final Set<int> _free;

  static const int _pagesPerRead = 64;
  static const int _tableLeaf = 13;

  /// Opens the file at [path], or returns null when its first page or its list
  /// of free pages is damaged too.
  static Future<DamagedPageReader?> open(String path) async {
    final file = await File(path).open();
    try {
      final Uint8List header;
      try {
        header = await file.read(100);
      } on FileSystemException {
        await file.close();
        return null;
      }
      if (header.length < 100 ||
          ascii.decode(header.sublist(0, 15), allowInvalid: true) !=
              'SQLite format 3') {
        await file.close();
        return null;
      }
      final view = ByteData.sublistView(header);
      final stated = view.getUint16(16);
      final pageSize = stated == 1 ? 65536 : stated;
      if (pageSize < 512 || pageSize & (pageSize - 1) != 0) {
        await file.close();
        return null;
      }
      final reader = DamagedPageReader._(
        file,
        pageSize,
        pageSize - header[20],
        await file.length() ~/ pageSize,
      );
      final free = await reader._freePages(view.getUint32(32));
      if (free == null) {
        await file.close();
        return null;
      }
      reader._free = free;
      return reader;
    } on Object {
      await file.close();
      rethrow;
    }
  }

  Future<void> close() => _file.close();

  Future<Set<int>?> _freePages(int firstTrunk) async {
    final free = <int>{};
    var trunk = firstTrunk;
    while (trunk != 0) {
      if (trunk > pageCount || !free.add(trunk)) return null;
      final page = ByteData.sublistView(await _pages(trunk, 1));
      final leaves = page.getUint32(4);
      if (leaves > _usable ~/ 4 - 2) return null;
      for (var index = 0; index < leaves; index += 1) {
        final leaf = page.getUint32(8 + 4 * index);
        if (leaf == 0 || leaf > pageCount) return null;
        free.add(leaf);
      }
      trunk = page.getUint32(0);
    }
    return free;
  }

  /// Pages [first] (counted from 1) and the [count] - 1 after it. A page the
  /// storage itself can't read any more is empty.
  Future<Uint8List> _pages(int first, int count) async {
    try {
      await _file.setPosition((first - 1) * _pageSize);
      return await _file.read(count * _pageSize);
    } on FileSystemException {
      if (count == 1) return Uint8List(_pageSize);
      final bytes = BytesBuilder(copy: false);
      for (var page = first; page < first + count; page += 1) {
        bytes.add(await _pages(page, 1));
      }
      return bytes.takeBytes();
    }
  }

  /// Hands [store] the rows of the pages after [afterPage], some pages at a
  /// time, each with its row ID, and the number of the last page read.
  Future<void> read({
    required Future<void> Function(List<PageRow> rows, int lastPage) store,
    int afterPage = 0,
  }) async {
    var next = afterPage + 1;
    while (next <= pageCount) {
      final count = math.min(_pagesPerRead, pageCount - next + 1);
      final bytes = await _pages(next, count);
      final rows = <PageRow>[];
      for (var index = 0; index < bytes.length ~/ _pageSize; index += 1) {
        if (_free.contains(next + index)) continue;
        await _readPage(
          Uint8List.sublistView(
            bytes,
            index * _pageSize,
            (index + 1) * _pageSize,
          ),
          next + index == 1 ? 100 : 0,
          rows,
        );
      }
      next += count;
      await store(rows, next - 1);
    }
  }

  Future<void> _readPage(Uint8List page, int start, List<PageRow> rows) async {
    if (page[start] != _tableLeaf) return;
    final view = ByteData.sublistView(page);
    final cells = view.getUint16(start + 3);
    if (start + 8 + 2 * cells > _usable) return;
    for (var index = 0; index < cells; index += 1) {
      try {
        final cell = _Bytes(page, view.getUint16(start + 8 + 2 * index));
        final size = cell.varint();
        final rowId = cell.varint();
        final payload = await _payload(cell, size);
        if (payload == null) continue;
        final values = _values(payload);
        if (values != null) rows.add((rowId: rowId, values: values));
      } on RangeError {
        // The cell reaches past its page: not a row.
      }
    }
  }

  /// The [size] bytes of a row at [cell]. What does not fit on the page goes
  /// on in a chain of others.
  Future<Uint8List?> _payload(_Bytes cell, int size) async {
    // Larger than any row of this package.
    if (size < 1 || size > 4 << 20) return null;
    final most = _usable - 35;
    if (size <= most) return cell.take(size);
    final least = (_usable - 12) * 32 ~/ 255 - 23;
    final share = least + (size - least) % (_usable - 4);
    final result = BytesBuilder(copy: false)
      ..add(cell.take(share <= most ? share : least));
    var next = cell.uint32();
    while (result.length < size) {
      if (next == 0 || next > pageCount || _free.contains(next)) return null;
      final page = await _pages(next, 1);
      next = ByteData.sublistView(page).getUint32(0);
      result.add(
        page.sublist(4, 4 + math.min(_usable - 4, size - result.length)),
      );
    }
    return result.takeBytes();
  }

  static List<Object?>? _values(Uint8List payload) {
    final header = _Bytes(payload, 0);
    final body = _Bytes(payload, header.varint());
    final end = body.position;
    if (end > payload.length) return null;
    final values = <Object?>[];
    while (header.position < end) {
      final type = header.varint();
      if (type < 0) return null;
      values.add(
        switch (type) {
          0 => null,
          1 => body.integer(1),
          2 => body.integer(2),
          3 => body.integer(3),
          4 => body.integer(4),
          5 => body.integer(6),
          6 => body.integer(8),
          7 => ByteData.sublistView(body.take(8)).getFloat64(0),
          8 => 0,
          9 => 1,
          >= 12 when type.isEven => body.take((type - 12) ~/ 2),
          >= 13 => utf8.decode(
              body.take((type - 13) ~/ 2),
              allowMalformed: true,
            ),
          _ => throw RangeError('Unknown value type.'),
        },
      );
    }
    // A row fills its bytes exactly; anything else is damage.
    return body.position == payload.length ? values : null;
  }
}

/// A row as a page holds it: the values in the order of the columns. A column
/// added to the table later can be missing at the end.
typedef PageRow = ({int rowId, List<Object?> values});

final class _Bytes {
  _Bytes(this._bytes, this.position);

  final Uint8List _bytes;
  int position;

  Uint8List take(int count) {
    final end = position + count;
    if (count < 0 || end > _bytes.length) {
      throw RangeError.range(end, 0, _bytes.length);
    }
    final taken = Uint8List.sublistView(_bytes, position, end);
    position = end;
    return taken;
  }

  int uint32() => ByteData.sublistView(take(4)).getUint32(0);

  int integer(int width) {
    final bytes = take(width);
    var value = bytes[0] >= 128 ? -1 : 0;
    for (final byte in bytes) {
      value = value << 8 | byte;
    }
    return value;
  }

  int varint() {
    var value = 0;
    for (var index = 0; index < 8; index += 1) {
      final byte = take(1)[0];
      value = value << 7 | byte & 127;
      if (byte < 128) return value;
    }
    return value << 8 | take(1)[0];
  }
}
