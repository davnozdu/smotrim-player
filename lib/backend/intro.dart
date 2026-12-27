/// The opening titles of a season, in seconds from the start of an episode.
class Intro {
  final int from;
  final int to;
  const Intro(this.from, this.to);

  List<int> toJson() => [from, to];

  static Intro? fromJson(Object? json) => switch (json) {
    [final int from, final int to] when to > from => Intro(from, to),
    _ => null,
  };
}

/// Learns from the viewer where the titles are. What they wind past in one
/// episode is offered to be skipped in the next. The provider marks no titles,
/// and finding them by the sound would mean loading other episodes meanwhile;
/// this costs nothing.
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

  (int, int)? _jump;
  // In this episode:
  bool _learnt = false;
  bool _shown = false;
  bool _done = false; // skipped, or not wanted
  int _ignored = 0;

  /// Another episode begins.
  void opened() {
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
        _ignored = 0;
        _keep(_known = Intro(from, to));
      }
    }
    final known = _known;
    if (known == null || _done || length < known.to) return false;
    final since = at - (known.from - _early);
    if (since >= 0 && since <= _shownFor && at < known.to - 5) {
      return _shown = true;
    }
    if (since > _shownFor && _shown) {
      // Offered and not wanted: once may be chance, twice it is in the wrong
      // place.
      _done = true;
      if (++_ignored >= 2) _keep(_known = null);
    }
    return false;
  }

  /// The viewer agreed. Returns the second to go to.
  int? take() {
    _learnt = _done = true;
    _ignored = 0;
    return _known?.to;
  }
}
