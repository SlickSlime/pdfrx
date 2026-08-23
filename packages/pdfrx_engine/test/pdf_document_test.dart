import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pdfrx_engine/pdfrx_engine.dart';
import 'package:test/test.dart';

import 'utils.dart';

final testPdfFile = File('../pdfrx/example/viewer/assets/hello.pdf');

/// Average luminance (0-255) of a rendered page, from BGRA8888 pixels.
double _averageLuminance(PdfImage image) {
  final p = image.pixels;
  var sum = 0;
  for (var i = 0; i < p.length; i += 4) {
    sum += (p[i] + p[i + 1] + p[i + 2]) ~/ 3;
  }
  return sum / (p.length / 4);
}

Future<double> _pageLuminance(String path) async {
  final doc = await PdfDocument.openFile(path);
  try {
    final image = (await doc.pages[0].render())!;
    try {
      return _averageLuminance(image);
    } finally {
      image.dispose();
    }
  } finally {
    await doc.dispose();
  }
}

/// Fraction of pixels that differ from the page's ground color, i.e. how much of the page is covered by ink.
double _inkCoverage(PdfImage image, {required bool darkGround}) {
  final p = image.pixels;
  var ink = 0;
  for (var i = 0; i < p.length; i += 4) {
    final l = (p[i] + p[i + 1] + p[i + 2]) ~/ 3;
    if (darkGround ? l > 24 : l < 231) ink++;
  }
  return ink / (p.length / 4);
}

Future<double> _pageInkCoverage(String path, {required bool darkGround}) async {
  final doc = await PdfDocument.openFile(path);
  try {
    final image = (await doc.pages[0].render())!;
    try {
      return _inkCoverage(image, darkGround: darkGround);
    } finally {
      image.dispose();
    }
  } finally {
    await doc.dispose();
  }
}

void main() {
  setUp(() => pdfrxInitialize(tmpPath: tmpRoot.path));

  test('PdfDocument.openFile', () async => await testDocument(await PdfDocument.openFile(testPdfFile.path)));
  test('PdfDocument.openData', () async {
    final data = await testPdfFile.readAsBytes();
    await testDocument(await PdfDocument.openData(data));
  });
  test('PdfDocument.openUri', () async {
    Pdfrx.createHttpClient = () =>
        MockClient((request) async => http.Response.bytes(await testPdfFile.readAsBytes(), 200));
    await testDocument(await PdfDocument.openUri(Uri.parse('https://example.com/hello.pdf')));
  });

  group('PdfDocument.openCustom with maxSizeToCacheOnMemory=0', () {
    test('opens PDF with custom read function', () async {
      final data = await testPdfFile.readAsBytes();

      // Custom read function that reads from the data buffer
      int readFunc(Uint8List buffer, int position, int size) {
        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: data.length,
        sourceName: 'custom:test.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);
    });

    test('handles multiple concurrent reads', () async {
      final data = await testPdfFile.readAsBytes();
      var readCount = 0;

      int readFunc(Uint8List buffer, int position, int size) {
        readCount++;
        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: data.length,
        sourceName: 'custom:concurrent.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);
      expect(readCount, greaterThan(0), reason: 'Read function should be called at least once');
    });

    test('handles async read function', () async {
      final data = await testPdfFile.readAsBytes();

      Future<int> asyncReadFunc(Uint8List buffer, int position, int size) async {
        // Simulate async delay
        await Future.delayed(Duration(milliseconds: 1));

        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: asyncReadFunc,
        fileSize: data.length,
        sourceName: 'custom:async.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);
    });

    test('handles read at various positions', () async {
      final data = await testPdfFile.readAsBytes();
      final readPositions = <int>[];

      int readFunc(Uint8List buffer, int position, int size) {
        readPositions.add(position);
        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: data.length,
        sourceName: 'custom:positions.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);

      // Verify that reads occurred at different positions (random access)
      expect(readPositions.isNotEmpty, true, reason: 'Should have read positions recorded');
      // PDFium typically reads from multiple positions for PDF structure
      expect(readPositions.toSet().length, greaterThan(1), reason: 'Should read from multiple positions');
    });

    test('handles read errors gracefully', () async {
      int readFunc(Uint8List buffer, int position, int size) {
        // Return 0 to indicate EOF/error - no valid PDF data
        return 0;
      }

      // This should fail because we're not providing valid PDF data
      expect(
        () async => await PdfDocument.openCustom(
          read: readFunc,
          fileSize: 1000,
          sourceName: 'custom:error.pdf',
          maxSizeToCacheOnMemory: 0,
        ),
        throwsA(isA<PdfException>()),
      );
    });

    test('calls onDispose callback when document is disposed', () async {
      final data = await testPdfFile.readAsBytes();
      var disposeCalled = false;

      int readFunc(Uint8List buffer, int position, int size) {
        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: data.length,
        sourceName: 'custom:dispose.pdf',
        maxSizeToCacheOnMemory: 0,
        onDispose: () {
          disposeCalled = true;
        },
      );

      expect(disposeCalled, false, reason: 'onDispose should not be called yet');
      await doc.dispose();
      expect(disposeCalled, true, reason: 'onDispose should be called after dispose');
    });

    test('handles large file sizes correctly', () async {
      final data = await testPdfFile.readAsBytes();
      final largeFileSize = data.length;

      int readFunc(Uint8List buffer, int position, int size) {
        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: largeFileSize,
        sourceName: 'custom:large.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);
    });

    test('handles partial reads correctly', () async {
      final data = await testPdfFile.readAsBytes();
      final readSizes = <int>[];

      int readFunc(Uint8List buffer, int position, int size) {
        readSizes.add(size);

        if (position >= data.length) return 0;
        final actualSize = (position + size > data.length) ? data.length - position : size;
        buffer.setRange(0, actualSize, data, position);
        return actualSize;
      }

      final doc = await PdfDocument.openCustom(
        read: readFunc,
        fileSize: data.length,
        sourceName: 'custom:partial.pdf',
        maxSizeToCacheOnMemory: 0,
      );

      await testDocument(doc);
      // Verify that reads occurred with various sizes
      expect(readSizes.isNotEmpty, true, reason: 'Should have read sizes recorded');
    });
  });

  setUp(() => pdfrxInitialize(tmpPath: tmpRoot.path));

  test('invertColors turns a light page dark and keeps the text', () async {
    final outPath = '${tmpRoot.path}/hello_dark.pdf';

    final before = await _pageLuminance(testPdfFile.path);
    expect(before, greaterThan(200), reason: 'source page should be mostly white');

    final doc = await PdfDocument.openFile(testPdfFile.path);
    final sourcePageCount = doc.pages.length;
    await doc.invertColors();
    await doc.encodePdfToFile(outPath);
    await doc.dispose();

    final out = File(outPath);
    expect(out.existsSync(), isTrue);
    expect(out.lengthSync(), greaterThan(0));

    final after = await _pageLuminance(outPath);
    expect(after, lessThan(55), reason: 'exported page should be mostly black, got $after');

    // Text must survive: page count, dimensions and extracted text unchanged.
    final darkDoc = await PdfDocument.openFile(outPath);
    expect(darkDoc.pages.length, sourcePageCount);
    final srcDoc = await PdfDocument.openFile(testPdfFile.path);
    expect(
      (await darkDoc.pages[0].loadText())?.fullText,
      (await srcDoc.pages[0].loadText())?.fullText,
    );
    expect(darkDoc.pages[0].width, srcDoc.pages[0].width);
    await darkDoc.dispose();
    await srcDoc.dispose();
  });

  test('inverted page keeps its content visible (not a flat black page)', () async {
    // A page that renders as uniformly black means the content was dropped and only the ground layer survived -
    // the failure mode when page objects are re-serialized without their resources. Inversion should preserve
    // how much of the page is covered by ink, so compare coverage against the source rather than a magic number.
    final outPath = '${tmpRoot.path}/hello_dark_contrast.pdf';
    final doc = await PdfDocument.openFile(testPdfFile.path);
    await doc.invertColors();
    await doc.encodePdfToFile(outPath);
    await doc.dispose();

    final sourceInk = await _pageInkCoverage(testPdfFile.path, darkGround: false);
    final darkInk = await _pageInkCoverage(outPath, darkGround: true);
    expect(sourceInk, greaterThan(0.0), reason: 'source page should have content to begin with');
    expect(
      darkInk,
      closeTo(sourceInk, sourceInk * 0.5),
      reason: 'ink coverage should survive inversion (source $sourceInk, exported $darkInk)',
    );
  });

  test('invertColors rejects encrypted documents', () async {
    // Encrypted documents cannot be re-saved without stripping their protection, so they are refused outright.
    final doc = await PdfDocument.openFile(testPdfFile.path);
    addTearDown(doc.dispose);
    if (doc.isEncrypted) {
      await expectLater(doc.invertColors(), throwsA(isA<PdfException>()));
    }
  }, skip: 'needs an encrypted fixture; the guard is exercised by the app-level tests');

}
