import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';

import 'core/i18n/i18n.dart';
import 'core/models/models.dart';
import 'core/state/app_state.dart';
import 'core/system_ui.dart';
import 'core/theme/theme.dart';
import 'core/ui/ui.dart';
import 'features/activity/activity_page.dart';
import 'features/config/config_page.dart';
import 'features/config/source_editor_page.dart';
import 'features/devices/devices_page.dart';
import 'features/home/home_page.dart';
import 'features/settings/settings_page.dart';

/// Root of the Flutter client. The whole app is rebuilt from one [AppState];
/// screens never construct their own core clients.
class EasytierApp extends StatefulWidget {
  const EasytierApp({super.key, required this.state});

  final AppState state;

  @override
  State<EasytierApp> createState() => _EasytierAppState();
}

class _EasytierAppState extends State<EasytierApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.state.setAppForeground(true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      widget.state.setAppForeground(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    I18n.locale = state.locale;
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => AppScope(
        state: state,
        child: MaterialApp(
          title: 'EasyTier',
          debugShowCheckedModeBanner: false,
          theme: buildEtTheme(brightness: Brightness.light),
          darkTheme: buildEtTheme(brightness: Brightness.dark),
          themeMode: state.themeMode,
          locale: state.locale,
          supportedLocales: const [Locale('en'), Locale('zh')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          // Keep the Android system bars in sync with the M3 surface (edge-to-edge).
          // `EASYTIER_DISABLE_ANIMATIONS` forces the reduced-motion rendering
          // path (used for deterministic headless screenshots and as an
          // accessibility override).
          builder: (context, child) {
            final disabled = const bool.fromEnvironment(
              'EASYTIER_DISABLE_ANIMATIONS',
            );
            final content = AnnotatedRegion<SystemUiOverlayStyle>(
              value: etSystemUiOverlayStyle(Theme.of(context).brightness),
              child: child ?? const SizedBox.shrink(),
            );
            if (!disabled) return content;
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: content,
            );
          },
          home: AppRoot(key: ValueKey(state.locale.languageCode)),
        ),
      ),
    );
  }
}

class AppRoot extends StatefulWidget {
  const AppRoot({super.key});

  @override
  State<AppRoot> createState() => _AppRootState();
}

class _AppRootState extends State<AppRoot> {
  bool _bootstrapped = false;
  bool _openingImport = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bootstrapped) return;
    _bootstrapped = true;
    final state = AppScope.read(context);
    if (!state.initialized) {
      // Defer so the first frame paints the splash instead of blocking on I/O.
      WidgetsBinding.instance.addPostFrameCallback((_) => state.bootstrap());
    }
  }

  void _maybeOpenPendingImport(AppState state) {
    if (_openingImport || state.pendingImportToml == null || !state.initialized) {
      return;
    }
    final raw = state.takePendingImport();
    if (raw == null) return;
    _openingImport = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        final base = state.activeConfig ??
            NetworkConfig(
              instanceName: 'imported-${state.instances.length + 1}',
              hostname: 'device',
              networkName: 'Imported Network',
            );
        final applied = await Navigator.of(context).push<NetworkConfig>(
          MaterialPageRoute<NetworkConfig>(
            builder: (_) => SourceEditorPage(
              initial: base,
              instanceId: state.activeId ?? '',
              initialSource: raw,
            ),
          ),
        );
        if (applied != null && mounted) {
          await state.saveConfig(applied);
          state.setDestination(EtDestination.config);
        }
      } finally {
        _openingImport = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    if (!state.initialized) return const _Splash();
    _maybeOpenPendingImport(state);

    return EtShell(
      current: state.destination,
      onSelect: (next) {
        EtHaptics.selection();
        state.setDestination(next);
      },
      activityBadge: state.unseenEvents,
      child: _TabTransition(
        index: state.destination.index,
        child: IndexedStack(
          index: state.destination.index,
          children: [
            for (final (index, page) in const [
              HomePage(),
              DevicesPage(),
              ConfigPage(),
              ActivityPage(),
              SettingsPage(),
            ].indexed)
              // Hidden tabs stay mounted (state/scroll preserved) but their
              // tickers are paused: the Home orb and traffic pulse must not
              // keep repainting while the user is on another tab.
              TickerMode(
                enabled: state.destination.index == index,
                child: page,
              ),
          ],
        ),
      ),
    );
  }
}

/// Fades and lifts the page body when the selected destination changes. The
/// [IndexedStack] keeps every tab's state; only the visible frame animates.
class _TabTransition extends StatefulWidget {
  const _TabTransition({required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  State<_TabTransition> createState() => _TabTransitionState();
}

class _TabTransitionState extends State<_TabTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: EtDuration.base,
    value: 1,
  );

  @override
  void didUpdateWidget(_TabTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      if (context.etReducedMotion) {
        _controller.value = 1;
      } else {
        _controller.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (context.etReducedMotion) return widget.child;
    final curved = CurvedAnimation(parent: _controller, curve: EtCurves.enter);
    return FadeTransition(
      opacity: Tween<double>(begin: 0.6, end: 1).animate(curved),
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.012),
          end: Offset.zero,
        ).animate(curved),
        child: widget.child,
      ),
    );
  }
}

class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) {
    final p = context.et;
    final reduced = context.etReducedMotion;
    return Scaffold(
      backgroundColor: p.bg,
      body: Center(
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: reduced ? 1 : 0, end: 1),
          duration: reduced ? Duration.zero : EtDuration.slow,
          curve: EtCurves.enter,
          builder: (context, t, child) => Opacity(
            opacity: t,
            child: Transform.scale(scale: 0.94 + t * 0.06, child: child),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const EtBrandMark(size: 72, radius: 20),
              const SizedBox(height: EtSpace.x5),
              Text(
                'EasyTier',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: EtSpace.x2),
              Text(
                'Starting core…',
                style: EtText.ui(size: EtType.bodySm, color: p.text3),
              ),
              const SizedBox(height: EtSpace.x6),
              // Determinate on purpose: an indeterminate bar schedules frames
              // forever, which makes every widget test (and golden) unable to
              // settle. The splash does not need to fake progress.
              SizedBox(
                width: 120,
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 0, end: 0.55),
                  duration: reduced ? Duration.zero : EtDuration.loopSweep,
                  curve: EtCurves.standard,
                  builder: (context, value, _) => LinearProgressIndicator(
                    value: value,
                    minHeight: 2,
                    backgroundColor: p.surface2,
                    color: p.accent,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
