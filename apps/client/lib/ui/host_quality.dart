import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'display_modes.dart';

class HostQuality extends StatefulWidget {
  const HostQuality(
    this.d, {
    super.key,
    required this.saving,
    required this.onSave,
  });
  final DeskController d;
  final bool saving;
  final ValueChanged<String?> onSave;
  @override
  State<HostQuality> createState() => _HostQualityState();
}

class _HostQualityState extends State<HostQuality> {
  List<DisplayMode>? local;
  bool probing = false;
  String? error;
  Future<void> _probe() async {
    if (probing) return;
    setState(() {
      probing = true;
      error = null;
    });
    try {
      final screens = await widget.d.call('displays.list');
      final outputs = (screens['displays'] as List? ?? [])
          .whereType<Map>()
          .toList();
      final screen =
          outputs
              .where(
                (o) =>
                    o['display_id'] != null &&
                    o['display_id'] == widget.d.capture['display_id'],
              )
              .firstOrNull ??
          outputs.where((o) => o['primary'] == true).firstOrNull ??
          outputs.firstOrNull;
      final probe = await widget.d.call('platform.probe');
      final maps = <Map>[
        ...(probe['formats'] as List? ?? []).whereType<Map>(),
        for (final a in (probe['adapters'] as List? ?? []).whereType<Map>())
          if (screen?['adapter'] == null || screen?['adapter'] == a['adapter'])
            ...(a['formats'] as List? ?? []).whereType<Map>(),
      ];
      final rates = displayModes(
        maps
            .where(
              (m) =>
                  m['hardware'] == true &&
                  (m['display_id'] == null ||
                      m['display_id'] == screen?['display_id']),
            )
            .toList(),
        streaming: true,
      );
      if (mounted) {
        local = rates.where((m) {
          final w = screen?['width'],
              h = screen?['height'],
              hz = screen?['refresh_hz'];
          return screen != null &&
              w is num &&
              h is num &&
              hz is num &&
              hz > 0 &&
              m.width <= w &&
              m.height <= h &&
              m.fps * 1000 / 1001 <= hz + .01;
        }).toList();
      }
    } catch (e) {
      if (mounted) error = userActionError(e);
    } finally {
      if (mounted) setState(() => probing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.d,
        pref = parseQualityPreference(d.desktopSettings['quality']);
    final offered = d.isSessionHost && d.ready ? d.profileFormats : null;
    final options = offered != null
        ? displayModes(offered, streaming: true)
        : local ?? legacyDisplayPresets.keys.toList();
    final dims = options.map((m) => (m.width, m.height)).toSet();
    final sizes = dims.toList();
    final rates = options.where(
      (m) => m.width == pref?.width && m.height == pref?.height,
    );
    final disabled = widget.saving || probing || !d.signedIn;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('被控端默认画质', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
            pref == null
                ? '自动 · 优先使用主机屏幕原生像素。'
                : options.contains(pref)
                ? '下次屏幕会话优先采用此档位。'
                : '已保存 ${pref.width} × ${pref.height} · ${pref.fps} FPS，本机尚未确认该档位。',
            style: const TextStyle(color: muted, fontSize: 12),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                flex: 2,
                child: DropdownButtonFormField<(int, int)>(
                  key: const Key('default-profile-size'),
                  isExpanded: true,
                  initialValue: pref == null
                      ? (0, 0)
                      : dims.contains((pref.width, pref.height))
                      ? (pref.width, pref.height)
                      : null,
                  decoration: const InputDecoration(labelText: '分辨率'),
                  items: [
                    const DropdownMenuItem(
                      value: (0, 0),
                      child: Text('自动 · 屏幕原生'),
                    ),
                    for (final size in sizes)
                      DropdownMenuItem(
                        value: size,
                        child: Text(
                          streamSizeName(size),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: disabled
                      ? null
                      : (s) {
                          if (s == null) return;
                          if (s == (0, 0)) {
                            widget.onSave(null);
                            return;
                          }
                          final candidates = options.where(
                            (m) => m.width == s.$1 && m.height == s.$2,
                          );
                          widget.onSave(
                            qualityPreference(
                              candidates
                                      .where((m) => m.fps == (pref?.fps ?? 60))
                                      .firstOrNull ??
                                  candidates.first,
                            ),
                          );
                        },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: DropdownButtonFormField<int>(
                  key: const Key('default-profile-rate'),
                  initialValue: rates.any((m) => m.fps == pref?.fps)
                      ? pref?.fps
                      : null,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '帧率'),
                  items: [
                    for (final m in rates)
                      DropdownMenuItem(
                        value: m.fps,
                        child: Text('${m.fps} FPS'),
                      ),
                  ],
                  onChanged: disabled
                      ? null
                      : (v) {
                          if (v != null) {
                            widget.onSave(
                              qualityPreference(
                                rates.firstWhere((m) => m.fps == v),
                              ),
                            );
                          }
                        },
                ),
              ),
            ],
          ),
          if (offered == null)
            TextButton.icon(
              onPressed: disabled ? null : _probe,
              icon: const Icon(Icons.memory_rounded, size: 16),
              label: Text(probing ? '检测中…' : '检测本机显示器与硬件编码档位'),
            ),
          if (error != null)
            Text(error!, style: const TextStyle(color: danger)),
        ],
      ),
    );
  }
}
