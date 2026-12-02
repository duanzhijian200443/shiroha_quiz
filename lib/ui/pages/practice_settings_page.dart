import 'package:flutter/material.dart';

import '../../application/practice/immediate_practice.dart';
import '../../application/practice/practice_origin.dart';

/// Profile-wide defaults. Saved rounds keep their own settings until completed.
class PracticeSettingsPage extends StatefulWidget {
  const PracticeSettingsPage({super.key, required this.command});
  final ImmediatePracticeCommand command;

  @override
  State<PracticeSettingsPage> createState() => _PracticeSettingsPageState();
}

class _PracticeSettingsPageState extends State<PracticeSettingsPage> {
  PracticeMode _mode = PracticeMode.immediate;
  PracticeStrategy _strategy = PracticeStrategy.smart;
  bool _manual = false, _loading = true, _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final value = await widget.command.globalPreferences();
      if (!mounted) return;
      setState(() {
        _mode = value.mode;
        _strategy = value.strategy;
        _manual = value.manualRating;
        _loading = false;
        _error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '练习设置读取失败，请重试';
        });
      }
    }
  }

  Future<void> _save(
      {PracticeMode? mode, PracticeStrategy? strategy, bool? manual}) async {
    if (_saving || _loading) return;
    setState(() => _saving = true);
    try {
      await widget.command.setGlobalPreferences((
        mode: mode ?? _mode,
        strategy: strategy ?? _strategy,
        manualRating: manual ?? _manual
      ));
      if (!mounted) return;
      setState(() {
        _mode = mode ?? _mode;
        _strategy = strategy ?? _strategy;
        _manual = manual ?? _manual;
        _error = null;
      });
    } catch (_) {
      if (mounted) setState(() => _error = '练习设置保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('练习设置')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(padding: const EdgeInsets.all(16), children: [
                if (_error != null)
                  ListTile(
                      title: Text(_error!),
                      trailing: TextButton(
                          onPressed: _load, child: const Text('重试'))),
                const Text('练习模式'),
                const SizedBox(height: 8),
                SegmentedButton<PracticeMode>(
                    key: const ValueKey('practice-global-mode'),
                    segments: const [
                      ButtonSegment(
                          value: PracticeMode.immediate, label: Text('即时答题')),
                      ButtonSegment(
                          value: PracticeMode.batch, label: Text('集中答题')),
                    ],
                    selected: {_mode},
                    onSelectionChanged: _saving || _error != null
                        ? null
                        : (values) => _save(mode: values.single)),
                const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('新练习使用此设置。未完成的练习会保留原模式和进度。')),
                const Text('判定策略'),
                for (final strategy in PracticeStrategy.values)
                  ListTile(
                      key:
                          ValueKey('practice-global-strategy-${strategy.name}'),
                      title: Text(switch (strategy) {
                        PracticeStrategy.smart => '智能判定',
                        PracticeStrategy.mixed => '混合判定',
                        PracticeStrategy.self => '全部自评',
                      }),
                      trailing: Icon(_strategy == strategy
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked),
                      selected: _strategy == strategy,
                      enabled: !_saving && _error == null,
                      onTap: () => _save(strategy: strategy)),
                SwitchListTile(
                    key: const ValueKey('practice-global-manual-rating'),
                    title: const Text('手动评级'),
                    subtitle: const Text('确认时选择重来、困难、顺利或极易'),
                    value: _manual,
                    onChanged: _saving || _error != null
                        ? null
                        : (value) => _save(manual: value)),
              ]),
      );
}
