import 'dart:async';

import 'package:flutter/material.dart';
import 'package:open_tv/backend/subscriber.dart';
import 'package:open_tv/l10n/strings.dart';
import 'package:open_tv/restore_login.dart';
import 'package:open_tv/subscription_dialog.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

const _site = 'smotrim.cz';

/// Shows our service for three seconds when the app starts, then [child]. Not
/// to be skipped, only put off for some days; and never shown to a subscriber
/// (see [Subscriber]).
class OfferGate extends StatefulWidget {
  final bool show;
  final Widget child;
  const OfferGate({super.key, required this.show, required this.child});

  @override
  State<OfferGate> createState() => _OfferGateState();
}

class _OfferGateState extends State<OfferGate> {
  static const _time = Duration(seconds: 3);
  late bool _showing = widget.show;
  Timer? _timer;
  bool _putOff = false;

  @override
  void initState() {
    super.initState();
    if (!_showing) return;
    // Counted from the moment it is on the screen: a weak box takes a while.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _timer = Timer(_time, () => setState(() => _showing = false));
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _later() {
    if (_putOff) return;
    setState(() => _putOff = true);
    unawaited(Subscriber.remindLater());
  }

  @override
  Widget build(BuildContext context) {
    if (!_showing) return widget.child;
    final s = S.of(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: OfferPanel(
            buttons: [
              FilledButton.icon(
                autofocus: true,
                icon: Icon(_putOff ? Icons.check : Icons.schedule),
                label: Text(_putOff ? s.offerPutOff : s.offerLater),
                onPressed: _later,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What a subscription gives and where to get one.
class OfferPanel extends StatelessWidget {
  final String? title;
  final List<Widget> buttons;
  const OfferPanel({super.key, this.title, this.buttons = const []});

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, box) => _build(context, box.maxWidth));

  Widget _build(BuildContext context, double width) {
    final s = S.of(context);
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title ?? s.offerTitle,
          style: const TextStyle(fontSize: 30, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 18),
        for (final (icon, line) in [
          (Icons.live_tv, s.offerChannels),
          (Icons.movie_filter, s.offerLibrary),
          (Icons.history, s.offerArchive),
          (Icons.hd, s.offerQuality),
          (Icons.block, s.offerNoAds),
          (Icons.support_agent, s.offerSupport),
        ])
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                Icon(icon, color: Colors.lightBlueAccent, size: 26),
                const SizedBox(width: 14),
                Flexible(
                  child: Text(line, style: const TextStyle(fontSize: 18)),
                ),
              ],
            ),
          ),
        if (buttons.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Wrap(spacing: 12, runSpacing: 12, children: buttons),
          ),
      ],
    );
    final address = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Not on an upright phone, which cannot scan its own screen.
        if (width >= 600) ...[
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
            ),
            child: QrImageView(
              data: 'https://$_site',
              size: 170,
              padding: EdgeInsets.zero,
            ),
          ),
          const SizedBox(height: 14),
        ],
        Text(s.offerWhere, style: const TextStyle(color: Colors.white70)),
        const Text(
          _site,
          style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold),
        ),
      ],
    );
    // Shrunk to fit: nobody scrolls in three seconds.
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Container(
          width: width,
          padding: const EdgeInsets.all(28),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 56,
            runSpacing: 28,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: text,
              ),
              // For a finger; a remote has the code to scan.
              GestureDetector(
                onTap: () => launchUrl(
                  Uri.parse('https://$_site'),
                  mode: LaunchMode.externalApplication,
                ).then<void>((_) {}, onError: (_) {}),
                child: address,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// In place of the film library for those who are not our subscribers.
class LibraryOffer extends StatelessWidget {
  /// Had a subscription, and it is over.
  final bool lapsed;
  const LibraryOffer({super.key, required this.lapsed});

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return OfferPanel(
      title: lapsed ? s.offerLapsedTitle : s.offerLibraryTitle,
      buttons: [
        FilledButton.icon(
          autofocus: true,
          icon: const Icon(Icons.how_to_reg),
          label: Text(lapsed ? s.renewSubscription : s.becomeSubscriber),
          onPressed: () => showDialog(
            context: context,
            builder: (_) => SubscriptionDialog(becomeSubscriber: !lapsed),
          ),
        ),
        OutlinedButton.icon(
          icon: const Icon(Icons.login),
          label: Text(s.offerLogin),
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => const RestoreLoginPage(showSkip: false),
            ),
          ),
        ),
      ],
    );
  }
}
