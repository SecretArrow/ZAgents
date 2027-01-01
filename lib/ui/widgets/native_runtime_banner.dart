import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../services/opencode_native_runtime.dart';
import '../theme.dart';

/// v1.70.0 — the zero-setup OpenCode Native progress banner.
///
/// Selecting OpenCode Native and sending the first message unpacks a
/// ~700 MB Ubuntu machine and boots `opencode serve` BEHIND that
/// message — minutes of work that used to happen invisibly (or behind
/// a blind spinner). This banner sits above the composer whenever the
/// embedded runtime is installing or booting while the native engine is
/// the active provider, and shows:
///
/// * a REAL percentage + linear bar while the rootfs unpacks (the
///   runtime samples the extracted tree), or
/// * an indeterminate spinner while proot/serve boots (log-line detail
///   as the status text).
///
/// It renders nothing for every other engine and every idle phase, so
/// the chat layout is untouched for everyone not using the feature.
class NativeRuntimeBanner extends ConsumerWidget {
  const NativeRuntimeBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppSettings settings = ref.watch(settingsProvider);
    if (settings.engine != LlmEngine.opencodeNative) {
      return const SizedBox.shrink();
    }
    // Same read pattern as the Settings card: prefer the live stream
    // value, fall back to the runtime's current snapshot before the
    // first event lands.
    final OpenCodeNativeState native =
        ref.watch(opencodeNativeStateProvider).value ??
        ref.watch(opencodeNativeRuntimeProvider).state;
    final bool busy =
        native.phase == OpenCodeNativePhase.installing ||
        native.phase == OpenCodeNativePhase.starting;
    if (!busy) return const SizedBox.shrink();

    final AppStrings strings = stringsOf(context);
    final String title = native.phase == OpenCodeNativePhase.installing
        ? strings.opencodeNativeStatusInstalling
        : strings.opencodeNativeStatusStarting;
    final String detail = native.message.trim();
    final int? percent = native.progress == null
        ? null
        : (native.progress! * 100).round();

    return Material(
      key: const Key('native-runtime-banner'),
      color: context.zSurfaceAlt,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    detail.isEmpty ? title : '$title — $detail',
                    key: const Key('native-runtime-banner-status'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (percent != null)
                  Text(
                    '$percent%',
                    key: const Key('native-runtime-banner-percent'),
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
            if (native.progress != null) ...<Widget>[
              const SizedBox(height: 6),
              LinearProgressIndicator(
                key: const Key('native-runtime-banner-bar'),
                value: native.progress,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
