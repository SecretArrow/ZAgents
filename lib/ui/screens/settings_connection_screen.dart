import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../theme.dart';
import 'context_screen.dart';
import 'node_screen.dart';
import 'ollama_manage_screen.dart';
import 'providers_screen.dart';

/// v1.72.0 — the "Connection & Providers" category of the Settings hub:
/// the provider summary tile, the Local AI (Ollama-compatible) manager,
/// the Node.js runtime manager and the Context manager. Pure
/// reorganization of the former single-page Settings screen — every
/// tile keeps its exact key and behavior.
class SettingsConnectionScreen extends ConsumerWidget {
  const SettingsConnectionScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    final int contextActive =
        (ref.watch(contextListProvider).value ??
                ref.read(contextRepositoryProvider).load())
            .where((ContextEntry e) => e.enabled)
            .length;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatConnection)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Provider --------------------------------------------------
            _sectionTitle(strings.providerSection),
            _card(
              context,
              child: _ProviderSummaryTile(
                settings: settings,
                strings: strings,
                palette: palette,
              ),
            ),
            const SizedBox(height: 16),

            // -- Local AI / Ollama Manage (v1.51.0) --------------------------
            // On-device LLM runtime: the bundled llama-server runs
            // Ollama-compatible GGUF models on 127.0.0.1. The tile opens the
            // four-tab manager (server / catalog / installed / downloads)
            // which also fills the built-in "Local AI" provider preset.
            _sectionTitle(strings.ollamaSectionTitle),
            _card(
              context,
              child: ListTile(
                key: const Key('ollama-manage-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.memory_rounded),
                title: Text(strings.ollamaTileTitle),
                subtitle: Text(
                  strings.ollamaTileSubtitle,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const OllamaManageScreen(),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),

            // -- Node.js ---------------------------------------------------
            _sectionTitle(strings.nodeSection),
            _card(
              context,
              child: ListTile(
                key: const Key('node-manager-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.javascript_rounded),
                title: Text(strings.nodeManagerTitle),
                subtitle: Text(
                  strings.nodeManagerHint,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const NodeScreen()),
                ),
              ),
            ),
            const SizedBox(height: 16),

            // -- Context ---------------------------------------------------
            _sectionTitle(strings.contextSection),
            _card(
              context,
              child: ListTile(
                key: const Key('context-manager-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.format_quote_rounded),
                title: Text(strings.contextManagerTitle),
                subtitle: Text(
                  strings.contextActiveCount(contextActive),
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const ContextScreen(),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// Compact summary of the active provider connection. Opens the full-screen
/// [ProvidersScreen] where CRUD happens (the old inline fields + modal
/// dialog were cramped, overflowed under the keyboard and lost edits).
class _ProviderSummaryTile extends StatelessWidget {
  const _ProviderSummaryTile({
    required this.settings,
    required this.strings,
    required this.palette,
  });

  final AppSettings settings;
  final AppStrings strings;
  final ZPalette palette;

  @override
  Widget build(BuildContext context) {
    final ProviderPreset? active = settings.activePreset;
    final bool hasKey = active?.hasKey ?? settings.apiKey.trim().isNotEmpty;
    final String host = presetHostLabel(settings.baseUrl);
    return ListTile(
      key: const Key('providers-tile'),
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        Icons.dns_rounded,
        size: 24,
        color: hasKey ? kAccentColor : palette.muted,
      ),
      title: Text(
        settings.providerName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      ),
      subtitle: Row(
        children: <Widget>[
          Flexible(
            child: Text(
              <String>[
                if (host.isNotEmpty) host,
                settings.model.isNotEmpty ? settings.model : '—',
              ].join('  ·  '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: palette.muted),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            hasKey ? '· ${strings.presetHasKey}' : '· ${strings.presetNoKey}',
            style: TextStyle(
              fontSize: 11,
              color: hasKey ? Colors.green.shade400 : palette.muted,
            ),
          ),
        ],
      ),
      trailing: Icon(Icons.chevron_right_rounded, color: palette.muted),
      onTap: () => Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => const ProvidersScreen())),
    );
  }
}

Widget _sectionTitle(String text) => Padding(
  padding: const EdgeInsets.only(bottom: 8, left: 4),
  child: Text(
    text.toUpperCase(),
    style: const TextStyle(
      fontSize: 11,
      letterSpacing: 1.2,
      fontWeight: FontWeight.w700,
      color: kMutedTextColor,
    ),
  ),
);

Widget _card(BuildContext context, {required Widget child}) => Container(
  decoration: BoxDecoration(
    color: context.zSurface,
    borderRadius: BorderRadius.circular(16),
    border: Border.all(color: context.zBorder),
  ),
  // Material so ListTiles can paint their ink on a proper ancestor.
  child: Material(
    type: MaterialType.transparency,
    child: Padding(padding: const EdgeInsets.all(16), child: child),
  ),
);
