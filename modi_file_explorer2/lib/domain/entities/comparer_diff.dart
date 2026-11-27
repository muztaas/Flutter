enum ComparerContentKind { text, image, video, audio, binary }

enum ComparerTextEncoding {
  automatic,
  utf8,
  utf16LittleEndian,
  utf16BigEndian,
  windows1252,
}

enum ComparerWhitespaceMode { preserve, trimEdges, removeAll }

class ComparerTextOptions {
  const ComparerTextOptions({
    this.whitespaceMode = ComparerWhitespaceMode.preserve,
    this.ignoreCase = false,
    this.ignoreBlankLines = false,
    this.ignoreLineEndings = false,
    this.wrapLines = false,
    this.tabWidth = 4,
    this.encoding = ComparerTextEncoding.automatic,
    this.unified = false,
    this.synchronize = true,
  });

  final ComparerWhitespaceMode whitespaceMode;
  final bool ignoreCase;
  final bool ignoreBlankLines;
  final bool ignoreLineEndings;
  final bool wrapLines;
  final int tabWidth;
  final ComparerTextEncoding encoding;
  final bool unified;
  final bool synchronize;

  Map<String, Object?> toJson() => {
    'whitespaceMode': whitespaceMode.name,
    'ignoreCase': ignoreCase,
    'ignoreBlankLines': ignoreBlankLines,
    'ignoreLineEndings': ignoreLineEndings,
    'wrapLines': wrapLines,
    'tabWidth': tabWidth,
    'encoding': encoding.name,
    'unified': unified,
  };

  ComparerTextOptions copyWith({
    ComparerWhitespaceMode? whitespaceMode,
    bool? ignoreCase,
    bool? ignoreBlankLines,
    bool? ignoreLineEndings,
    bool? wrapLines,
    int? tabWidth,
    ComparerTextEncoding? encoding,
    bool? unified,
    bool? synchronize,
  }) => ComparerTextOptions(
    whitespaceMode: whitespaceMode ?? this.whitespaceMode,
    ignoreCase: ignoreCase ?? this.ignoreCase,
    ignoreBlankLines: ignoreBlankLines ?? this.ignoreBlankLines,
    ignoreLineEndings: ignoreLineEndings ?? this.ignoreLineEndings,
    wrapLines: wrapLines ?? this.wrapLines,
    tabWidth: tabWidth ?? this.tabWidth,
    encoding: encoding ?? this.encoding,
    unified: unified ?? this.unified,
    synchronize: synchronize ?? this.synchronize,
  );
}

class ComparerTextDiffRow {
  const ComparerTextDiffRow({
    required this.leftLine,
    required this.rightLine,
    required this.kind,
  });

  final int? leftLine;
  final int? rightLine;
  final String kind;

  bool get isDifferent => kind != 'equal';
}

class ComparerTextDiffResult {
  const ComparerTextDiffResult({
    required this.leftLines,
    required this.rightLines,
    required this.rows,
    required this.differenceCount,
    required this.leftEncoding,
    required this.rightEncoding,
    required this.leftLineEnding,
    required this.rightLineEnding,
    required this.truncated,
    required this.simplified,
    this.tooLarge = false,
    this.limitReason,
  });

  final List<String> leftLines;
  final List<String> rightLines;
  final List<ComparerTextDiffRow> rows;
  final int differenceCount;
  final String leftEncoding;
  final String rightEncoding;
  final String leftLineEnding;
  final String rightLineEnding;
  final bool truncated;
  final bool simplified;
  final bool tooLarge;
  final String? limitReason;
}

class ComparerBinaryDiffRange {
  const ComparerBinaryDiffRange(this.start, this.end);

  final int start;
  final int end;
}

class ComparerBinaryDiffResult {
  const ComparerBinaryDiffResult({
    required this.leftSize,
    required this.rightSize,
    required this.firstDifferenceOffset,
    required this.differingBytes,
    required this.differenceRangeCount,
    required this.differenceRanges,
    required this.rangesTruncated,
  });

  final int leftSize;
  final int rightSize;
  final int? firstDifferenceOffset;
  final int differingBytes;
  final int differenceRangeCount;
  final List<ComparerBinaryDiffRange> differenceRanges;
  final bool rangesTruncated;
}
