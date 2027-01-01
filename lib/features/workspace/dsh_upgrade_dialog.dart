import 'dart:convert';

import 'package:flutter/material.dart';

import '../../agent/dsh_cli.dart';
import '../../agent/dsh_runtime.dart';
import '../../core/app_language.dart';
import '../../core/version_compare.dart';
import '../../ssh/tunnel_session.dart';

enum _Phase { loading, ready, upgrading, done, error }

/// Shows the host's current + latest DeepSeek Harness version and upgrades it
/// via the package manager that owns the installed CLI.
class DshUpgradeDialog extends StatefulWidget {
  const DshUpgradeDialog({super.key, required this.session, this.onRestart});

  final TunnelSession session;

  /// Called after stopping the TinyDesk-owned dsh web process so the active
  /// connection can restart it with the newly installed version.
  final Future<void> Function()? onRestart;

  @override
  State<DshUpgradeDialog> createState() => _DshUpgradeDialogState();
}

class _DshUpgradeDialogState extends State<DshUpgradeDialog> {
  _Phase _phase = _Phase.loading;
  DshCli? _cli;
  String? _current;
  String? _latest;
  String? _doneVersion;
  String? _error;

  @override
  void initState() {
    super.initState();
    _check();
  }

  String? _parseRegistryVersion(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) {
        final version = json['version'];
        if (version is String && version.isNotEmpty) return version;
      }
    } catch (_) {}
    final match = RegExp(r'"version"\s*:\s*"([^"]+)"').firstMatch(body);
    return match?.group(1);
  }

  bool get _upToDate {
    final current = _current;
    final latest = _latest;
    if (current == null || latest == null) return false;
    return compareVersions(current, latest) >= 0;
  }

  Future<void> _check() async {
    setState(() {
      _phase = _Phase.loading;
      _error = null;
    });
    try {
      final cli = await resolveDshCli(widget.session.runCommand);
      if (cli == null) {
        if (!mounted) return;
        setState(() {
          _phase = _Phase.error;
          _cli = null;
          _current = null;
          _error = AppL10n.t.dshNotInstalled;
        });
        return;
      }
      _cli = cli;

      final currentRaw = await widget.session.runCommand(
        cli.command('--version'),
      );
      final current = parseDshVersion(currentRaw);
      if (current == null) {
        throw FormatException(AppL10n.t.dshParseVersionFailed);
      }

      String? latest;
      try {
        final registry = await widget.session.runCommand(
          'curl -fsSL --max-time 10 "https://registry.npmjs.org/@deepseek-ai%2Fdsh/latest"',
        );
        latest = _parseRegistryVersion(registry);
      } catch (_) {}
      if (latest == null) {
        try {
          final npm = await widget.session.runCommand(
            'npm view @deepseek-ai/dsh version',
          );
          latest = parseDshVersion(npm);
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() {
        _current = current;
        _latest = latest;
        _phase = _Phase.ready;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.error;
        _error = AppL10n.t.dshVersionReadFailed(_describe(error));
      });
    }
  }

  String _installCommand(DshCli cli) {
    final path = cli.executable.toLowerCase();
    final String direct;
    if (path.contains('/.bun/') || path.contains('/bun/')) {
      direct = 'bun add -g @deepseek-ai/dsh@latest';
    } else if (path.contains('pnpm')) {
      direct = 'pnpm add -g @deepseek-ai/dsh@latest';
    } else {
      direct = 'npm install -g @deepseek-ai/dsh@latest';
    }
    return cli.loginShellCommand(direct);
  }

  Future<void> _upgrade() async {
    final cli = _cli;
    if (cli == null) {
      await _check();
      return;
    }
    setState(() {
      _phase = _Phase.upgrading;
      _error = null;
    });
    try {
      await widget.session.runCommand(_installCommand(cli));
      // Restart the TinyDesk-owned web service so the new version takes
      // effect. Best effort: the upgrade itself already succeeded.
      if (widget.onRestart != null) {
        try {
          await DshRuntime.stopOwned(widget.session);
          await widget.onRestart!();
        } catch (_) {}
      }
      String? version;
      try {
        // An upgrade may move the binary, so resolve it again.
        final refreshed = await resolveDshCli(widget.session.runCommand) ?? cli;
        _cli = refreshed;
        final raw = await widget.session.runCommand(
          refreshed.command('--version'),
        );
        version = parseDshVersion(raw);
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _phase = _Phase.done;
        _doneVersion = version;
        if (version != null) _current = version;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.error;
        _error = AppL10n.t.upgradeFailed(_describe(error));
      });
    }
  }

  /// Turns a raw command failure into a single readable line.
  String _describe(Object error) {
    if (error is TunnelCommandException) {
      final detail = error.stderr
          .split('\n')
          .map(
            (line) => line
                .replaceFirst(RegExp(r'^(?:bash|zsh|sh): (?:line \d+: )?'), '')
                .trim(),
          )
          .firstWhere((line) => line.isNotEmpty, orElse: () => '');
      if (detail.isNotEmpty) return detail;
      return AppL10n.t.commandFailedCodeOnly(error.exitCode.toString());
    }
    return error.toString();
  }

  Widget _versionRow(String label, String? value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Text(
            value ?? '—',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(AppL10n.t.dshVersionLabel),
      content: switch (_phase) {
        _Phase.loading => Row(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 14),
            Text(AppL10n.t.checkingVersions),
          ],
        ),
        _Phase.upgrading => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _versionRow(AppL10n.t.currentVersion, _current),
            _versionRow(AppL10n.t.latestVersion, _latest),
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 10),
                Text(AppL10n.t.upgrading),
              ],
            ),
          ],
        ),
        _Phase.done => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _versionRow(AppL10n.t.currentVersion, _doneVersion ?? _current),
            const SizedBox(height: 10),
            Text(
              AppL10n.t.dshUpgradeDone,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        _Phase.error => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_current != null)
              _versionRow(AppL10n.t.currentVersion, _current),
            if (_latest != null) _versionRow(AppL10n.t.latestVersion, _latest),
            if (_current != null || _latest != null) const SizedBox(height: 10),
            Text(
              _error ?? AppL10n.t.operationFailed,
              style: TextStyle(color: scheme.error, fontSize: 12),
            ),
          ],
        ),
        _Phase.ready => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _versionRow(AppL10n.t.currentVersion, _current),
            _versionRow(AppL10n.t.latestVersion, _latest),
            if (_latest == null) ...[
              const SizedBox(height: 8),
              Text(
                AppL10n.t.latestUnknown,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ] else if (_upToDate) ...[
              const SizedBox(height: 8),
              Text(
                AppL10n.t.alreadyUpToDate,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      },
      actions: switch (_phase) {
        _Phase.upgrading => const [],
        _Phase.done => [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppL10n.t.done),
          ),
        ],
        _Phase.error => [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppL10n.t.close),
          ),
          FilledButton(onPressed: _check, child: Text(AppL10n.t.retry)),
        ],
        _Phase.loading => [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppL10n.t.cancel),
          ),
        ],
        _Phase.ready => [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppL10n.t.cancel),
          ),
          FilledButton(
            onPressed: _upToDate ? null : _upgrade,
            child: Text(AppL10n.t.upgrade),
          ),
        ],
      },
    );
  }
}
