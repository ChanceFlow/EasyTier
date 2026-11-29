import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/platform/app_directories.dart';
import '../../core/state/app_preferences.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme.dart';
import '../../core/ui/ui.dart';

/// Per-app Android Split Tunneling picker (All / Exclude / Only selected).
class SplitTunnelingPage extends StatefulWidget {
  const SplitTunnelingPage({super.key, this.appsLoader});

  final Future<List<InstalledAppInfo>> Function()? appsLoader;

  @override
  State<SplitTunnelingPage> createState() => _SplitTunnelingPageState();
}

class _SplitTunnelingPageState extends State<SplitTunnelingPage> {
  late Future<List<InstalledAppInfo>> _appsFuture;
  String _query = '';
  bool _showSystemApps = false;
  late SplitTunnelMode _mode;
  late Set<String> _selected;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _appsFuture = (widget.appsLoader ?? AppDirectories.listInstalledApps)();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final state = AppScope.read(context);
    _mode = state.splitTunnelMode;
    _selected = Set<String>.from(state.splitTunnelPackages);
  }

  void _commit(AppState state) {
    final sorted = _selected.toList()..sort();
    state.setSplitTunnel(mode: _mode, packages: sorted);
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final p = context.et;
    final theme = Theme.of(context);

    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        title: Text(
          I18n.t('Split tunneling'),
          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
        actions: [
          if (_selected.isNotEmpty && _mode != SplitTunnelMode.all)
            TextButton(
              onPressed: () {
                setState(() => _selected.clear());
                _commit(state);
              },
              child: Text(I18n.t('Clear')),
            ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              EtSpace.x4,
              EtSpace.x2,
              EtSpace.x4,
              EtSpace.x2,
            ),
            child: SegmentedButton<SplitTunnelMode>(
              key: const Key('split-mode-selector'),
              segments: [
                ButtonSegment(
                  value: SplitTunnelMode.all,
                  label: Text(I18n.t('All apps')),
                ),
                ButtonSegment(
                  value: SplitTunnelMode.exclude,
                  label: Text(I18n.t('Exclude')),
                ),
                ButtonSegment(
                  value: SplitTunnelMode.include,
                  label: Text(I18n.t('Only selected')),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (next) {
                setState(() => _mode = next.first);
                _commit(state);
              },
            ),
          ),
          if (_mode == SplitTunnelMode.all)
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(EtSpace.x6),
                  child: EtEmptyState(
                    icon: Symbols.apps,
                    title: I18n.t('All apps use the tunnel'),
                    message: I18n.t(
                      'Switch to Exclude or Only selected above to route specific apps around or through EasyTier.',
                    ),
                  ),
                ),
              ),
            )
          else ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                EtSpace.x4,
                EtSpace.x1,
                EtSpace.x4,
                EtSpace.x1,
              ),
              child: TextField(
                key: const Key('split-search-input'),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Symbols.search),
                  hintText: I18n.t('Search apps or package name'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (value) => setState(() => _query = value.trim().toLowerCase()),
              ),
            ),
            SwitchListTile(
              title: Text(I18n.t('Show system apps')),
              value: _showSystemApps,
              onChanged: (value) => setState(() => _showSystemApps = value),
            ),
            const Divider(height: 1),
            Expanded(
              child: FutureBuilder<List<InstalledAppInfo>>(
                future: _appsFuture,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final all = snapshot.data ?? const <InstalledAppInfo>[];
                  final filtered = all.where((app) {
                    if (!_showSystemApps &&
                        app.isSystem &&
                        !_selected.contains(app.packageName)) {
                      return false;
                    }
                    if (_query.isEmpty) return true;
                    return app.label.toLowerCase().contains(_query) ||
                        app.packageName.toLowerCase().contains(_query);
                  }).toList()
                    ..sort((a, b) {
                      final aSel = _selected.contains(a.packageName);
                      final bSel = _selected.contains(b.packageName);
                      if (aSel != bSel) return aSel ? -1 : 1;
                      return a.label.toLowerCase().compareTo(b.label.toLowerCase());
                    });

                  if (filtered.isEmpty) {
                    return Center(
                      child: Text(
                        I18n.t('No matching apps'),
                        style: EtText.ui(size: EtType.bodySm, color: p.text2),
                      ),
                    );
                  }

                  return ListView.builder(
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final app = filtered[index];
                      final checked = _selected.contains(app.packageName);
                      return CheckboxListTile(
                        value: checked,
                        title: Text(
                          app.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          app.packageName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: EtText.mono(size: EtType.caption, color: p.text2),
                        ),
                        onChanged: (value) {
                          setState(() {
                            if (value == true) {
                              _selected.add(app.packageName);
                            } else {
                              _selected.remove(app.packageName);
                            }
                          });
                          _commit(state);
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}
