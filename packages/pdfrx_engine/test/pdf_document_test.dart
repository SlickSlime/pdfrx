import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pdfrx_engine/pdfrx_engine.dart';
import 'package:test/test.dart';

import 'utils.dart';

final testPdfFile = File('../pdfrx/example/viewer/assets/hello.pdf');

/// Builds a minimal single-page PDF, so page geometry variants can be tested without binary fixtures.
///
/// [pageEntries] are extra entries for the page dictionary and [pagesEntries] for the page tree node, which is
/// how a page ends up inheriting its /MediaBox rather than carrying one.
File _buildMinimalPdf(
  String path, {
  String pageEntries = '/MediaBox[0 0 300 200]',
  String pagesEntries = '',
  String content = 'BT /F1 24 Tf 40 60 Td (Hello Dark) Tj ET',
}) {
  final objects = <String>[
    '<</Type/Catalog/Pages 2 0 R>>',
    '<</Type/Pages/Kids[3 0 R]/Count 1$pagesEntries>>',
    '<</Type/Page/Parent 2 0 R$pageEntries/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>',
    '<</Length ${content.length + 1}>>stream\n$content\nendstream',
    '<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>',
  ];

  final buffer = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(buffer.length);
    buffer.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xref = buffer.length;
  buffer.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    buffer.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  buffer.write('trailer<</Size ${objects.length + 1}/Root 1 0 R>>\nstartxref\n$xref\n%%EOF');

  final file = File(path)..writeAsStringSync(buffer.toString());
  return file;
}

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

  group('invertColors page geometry', () {
    // A page whose box is resolved wrongly shows up as white margins around the inverted area, or as a page
    // that is not darkened at all. /MediaBox inherited from the page tree is the case pdfium's
    // FPDFPage_GetMediaBox does not handle, and it is common in real documents.
    const defaultContent = 'BT /F1 24 Tf 40 60 Td (Hello Dark) Tj ET';
    final variants = {
      'explicit media box': (pageEntries: '/MediaBox[0 0 300 200]', pagesEntries: '', content: defaultContent),
      'rotated 90 degrees': (
        pageEntries: '/MediaBox[0 0 300 200]/Rotate 90',
        pagesEntries: '',
        content: defaultContent,
      ),
      'non-zero box origin': (
        pageEntries: '/MediaBox[100 50 400 250]',
        pagesEntries: '',
        // The text has to sit inside the box, which does not start at the origin.
        content: 'BT /F1 24 Tf 140 110 Td (Hello Dark) Tj ET',
      ),
      'inherited media box': (pageEntries: '', pagesEntries: '/MediaBox[0 0 300 200]', content: defaultContent),
      'crop box inside media box': (
        pageEntries: '/MediaBox[0 0 300 200]/CropBox[20 20 280 180]',
        pagesEntries: '',
        content: defaultContent,
      ),
    };

    for (final entry in variants.entries) {
      test(entry.key, () async {
        final safeName = entry.key.replaceAll(' ', '_');
        final source = _buildMinimalPdf(
          '${tmpRoot.path}/geometry_$safeName.pdf',
          pageEntries: entry.value.pageEntries,
          pagesEntries: entry.value.pagesEntries,
          content: entry.value.content,
        );
        final outPath = '${tmpRoot.path}/geometry_${safeName}_dark.pdf';

        final doc = await PdfDocument.openFile(source.path);
        await doc.invertColors();
        await doc.encodePdfToFile(outPath);
        await doc.dispose();

        expect(await _pageLuminance(source.path), greaterThan(200), reason: 'source should be a light page');
        expect(
          await _pageLuminance(outPath),
          lessThan(60),
          reason: 'whole page should be inverted, with no un-darkened margin',
        );
        expect(
          await _pageInkCoverage(outPath, darkGround: true),
          greaterThan(0.0),
          reason: 'page content should survive inversion',
        );
      });
    }
  });

  group('deduplicatePdfObjects', () {
    test('shrinks an inverted document without changing what it renders', () async {
      // invertColors wraps each page in a form XObject and pdfium copies the page resources into every one of
      // them, so a document with an embedded font grows by a copy of that font per page. Deduplication is what
      // brings it back down.
      final plainPath = '${tmpRoot.path}/dedup_plain.pdf';
      final dedupedPath = '${tmpRoot.path}/dedup_merged.pdf';

      for (final (path, deduplicate) in [(plainPath, false), (dedupedPath, true)]) {
        final doc = await PdfDocument.openFile(testPdfFile.path);
        await doc.invertColors();
        await doc.encodePdfToFile(path, deduplicateObjects: deduplicate);
        await doc.dispose();
      }

      expect(
        File(dedupedPath).lengthSync(),
        lessThan(File(plainPath).lengthSync()),
        reason: 'deduplication should remove the copied resources',
      );

      final plain = await PdfDocument.openFile(plainPath);
      final deduped = await PdfDocument.openFile(dedupedPath);
      addTearDown(() async {
        await plain.dispose();
        await deduped.dispose();
      });

      expect(deduped.pages.length, plain.pages.length);
      expect((await deduped.pages[0].loadText())?.fullText, (await plain.pages[0].loadText())?.fullText);
      expect(await _pageLuminance(dedupedPath), closeTo(await _pageLuminance(plainPath), 1.0));
    });

    test('leaves input untouched when it cannot be parsed', () {
      // Shrinking a file is never worth the risk of corrupting it, so anything unexpected is passed through.
      final garbage = Uint8List.fromList(List.generate(512, (i) => (i * 37) % 256));
      expect(deduplicatePdfObjects(garbage), garbage);

      final truncated = Uint8List.fromList(ascii.encode('%PDF-1.7\n1 0 obj\n<</Type/Catalog>>\nendobj\n'));
      expect(deduplicatePdfObjects(truncated), truncated);
    });

    test('refuses documents whose objects it cannot all see', () async {
      // The fixture is a hybrid-reference file: some objects live only in a cross-reference stream, invisible
      // to a classic-xref parser. Rewriting it would silently drop them, so it must be passed through untouched.
      final source = await File(testPdfFile.path).readAsBytes();
      expect(deduplicatePdfObjects(source), source);
    });

    test('preserves an ordinary document that was never inverted', () async {
      // Deduplication is not specific to inverted documents, so run it over one pdfium wrote and check that
      // what comes out still opens and renders the same.
      // Re-save the fixture through pdfium first, so the input uses plain cross-reference tables.
      final plainPath = '${tmpRoot.path}/dedup_source_plain.pdf';
      final saved = await PdfDocument.openFile(testPdfFile.path);
      await saved.encodePdfToFile(plainPath);
      await saved.dispose();

      final source = await File(plainPath).readAsBytes();
      final merged = deduplicatePdfObjects(source);
      final mergedPath = '${tmpRoot.path}/dedup_plain_source.pdf';
      await File(mergedPath).writeAsBytes(merged);

      final original = await PdfDocument.openFile(plainPath);
      final deduped = await PdfDocument.openFile(mergedPath);
      addTearDown(() async {
        await original.dispose();
        await deduped.dispose();
      });

      expect(deduped.pages.length, original.pages.length);
      expect((await deduped.pages[0].loadText())?.fullText, (await original.pages[0].loadText())?.fullText);
      expect(deduped.pages[0].width, original.pages[0].width);
      expect(await _pageLuminance(mergedPath), closeTo(await _pageLuminance(plainPath), 1.0));
    });
  });

  group('invertColors progress', () {
    test('reports every page in order', () async {
      final doc = await PdfDocument.openFile(testPdfFile.path);
      addTearDown(doc.dispose);

      final reported = <int>[];
      var reportedTotal = 0;
      final completed = await doc.invertColors(
        onProgress: (processed, total) {
          reported.add(processed);
          reportedTotal = total;
          return true;
        },
      );

      expect(completed, isTrue);
      expect(reportedTotal, doc.pages.length);
      expect(reported, List.generate(doc.pages.length, (i) => i + 1));
    });

    test('stops when the callback returns false', () async {
      final doc = await PdfDocument.openFile(testPdfFile.path);
      addTearDown(doc.dispose);
      // The fixture needs more than one page for stopping to be observable.
      expect(doc.pages.length, greaterThan(1));

      var calls = 0;
      final completed = await doc.invertColors(
        onProgress: (processed, total) {
          calls++;
          return false;
        },
      );

      expect(completed, isFalse);
      expect(calls, 1, reason: 'no further pages should be processed after a stop');
    });
  });
}
