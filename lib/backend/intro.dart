/// The opening titles of a season, in seconds from the start of an episode.
class Intro {
  final int from;
  final int to;

  /// The episode this was seen in.
  final int episode;

  /// Two episodes agree. Until then it is only a guess and is not shown.
  final bool sure;

  const Intro(this.from, this.to, this.episode, {this.sure = false});

  List<Object> toJson() => [from, to, episode, sure];

  static Intro? fromJson(Object? json) => switch (json) {
    [final int from, final int to, final int episode, final bool sure]
        when to > from =>
      Intro(from, to, episode, sure: sure),
    _ => null,
  };

  // The remote winds in steps of ten seconds, and nobody reaches for it at the
  // same moment twice.
  bool _agrees(int from, int to) =>
      (this.from - from).abs() <= 15 && (this.to - to).abs() <= 10;
}

/// Learns from the viewer where the titles are: the same stretch, wound past in
/// two different episodes. One jump may be anything, above all somebody looking
/// for the place they had got to; in doubt nothing is offered, and nothing is
/// ever skipped unasked. The provider marks no titles, and finding them by the
/// sound would mean loading other episodes meanwhile; this costs nothing.
class IntroWatch {
  Intro? _known;
  final void Function(Intro?) _keep;

  IntroWatch(this._known, this._keep);

  // The viewer sees the titles first and reaches for the remote then.
  static const _early = 8;
  static const _shownFor = 20;
  // So long after a jump another one still corrects it.
  static const _settled = 15;
  static const _latest = 600;

  int _episode = 0;
  (int, int)? _jump;
  // In this episode:
  bool _learnt = false;
  bool _shown = false;
  bool _done = false; // skipped, or not wanted

  /// An episode begins.
  void opened(int episode) {
    _episode = episode;
    _jump = null;
    _learnt = false;
    _shown = false;
    _done = false;
  }

  /// The viewer went from one second to another by hand.
  void jumped(int from, int to) {
    final before = _jump;
    final corrects =
        before != null && from >= before.$2 - 1 && from <= before.$2 + _settled;
    _jump = (corrects ? before.$1 : from, to);
  }

  /// Called while an episode plays. True while skipping is to be offered.
  bool tick(int at, int length) {
    final jump = _jump;
    if (jump != null) {
      if (at < jump.$2 + _settled) return false;
      _jump = null;
      final (from, to) = jump;
      final long = to - from;
      if (!_learnt &&
          length > _latest &&
          from <= _latest &&
          long >= 15 &&
          long <= 180) {
        _learnt = _done = true;
        _learn(from, to);
      }
    }
    final known = _known;
    if (known == null || !known.sure || _done || length < known.to) {
      return false;
    }
    final since = at - (known.from - _early);
    if (since >= 0 && since <= _shownFor && at < known.to - 5) {
      return _shown = true;
    }
    if (since > _shownFor && _shown) {
      _done = true;
      _keep(_known = null); // not wanted: it was in the wrong place
    }
    return false;
  }

  void _learn(int from, int to) {
    final known = _known;
    final agrees = known != null && known._agrees(from, to);
    _known = Intro(
      from,
      to,
      _episode,
      sure: agrees && (known.sure || known.episode != _episode),
    );
    _keep(_known);
  }

  /// The viewer agreed. Returns the second to go to.
  int? take() {
    _learnt = _done = true;
    return _known?.to;
  }
}
