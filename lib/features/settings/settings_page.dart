import 'dart:async';

// 設定画面（アカウント・暗号化・チャット・音声・通知・ログアウト）。

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../../app/app.dart';
import '../../app/session_reset.dart';
import '../../app/theme.dart';
import '../../app/ui_action.dart';
import '../../app/widgets/mv_avatar.dart';
import '../../app/widgets/mv_card.dart';
import '../../core/app_config.dart';
import '../../core/client_manager.dart';
import '../../core/logging.dart';
import '../../platform/desktop_shell.dart';
import '../../platform/notification_settings.dart';
import '../chat/chat_settings.dart';
import '../e2ee/bootstrap_wizard.dart';
import '../e2ee/key_backup.dart';
import '../e2ee/verification_dialog.dart';
import '../voice/ui/voice_settings_page.dart';

Future<void> openSettings(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsPage()));

Future<void> confirmLogout(BuildContext context, Client client) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('ログアウトしますか？'),
      content: const Text('リカバリーキーを保存していない場合、暗号化されたメッセージが読めなくなることがあります。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('キャンセル')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: MvColors.danger, foregroundColor: Colors.white),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('ログアウト'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  if (!context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    await performLogout(
      container: container,
      client: client,
      resetProviders: false,
    );
    if (!client.isLogged()) {
      rootNavigatorKey.currentState?.popUntil((r) => r.isFirst);
    }
  } catch (e, s) {
    log('auth').warning('ログアウトに失敗しました', e, s);
    rootMessengerKey.currentState?.showSnackBar(
      SnackBar(content: Text('ログアウトできませんでした: $e')),
    );
  }
}

enum _Section { account, security, chat, voice, notifications, about }

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  _Section _section = _Section.account;

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 760;
    final nav = _Nav(
      selected: _section,
      onSelect: (s) {
        setState(() => _section = s);
        if (!wide) {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                appBar: AppBar(title: Text(_titleOf(s)), backgroundColor: MvColors.base),
                body: _content(s),
              ),
            ),
          );
        }
      },
    );
    return Scaffold(
      backgroundColor: MvColors.base,
      appBar: AppBar(title: const Text('設定'), backgroundColor: MvColors.base, surfaceTintColor: Colors.transparent),
      body: wide
          ? Padding(
              padding: const EdgeInsets.all(MvSize.gap),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(width: 220, child: MvCard(shadow: false, child: nav)),
                  const SizedBox(width: MvSize.gap),
                  Expanded(child: MvCard(shadow: false, child: _content(_section))),
                ],
              ),
            )
          : nav,
    );
  }

  Widget _content(_Section s) => switch (s) {
    _Section.account => const _AccountSection(),
    _Section.security => const _SecuritySection(),
    _Section.chat => const _ChatSection(),
    _Section.voice => const VoiceSettingsPage(embedded: true),
    _Section.notifications => const _NotificationSection(),
    _Section.about => const _AboutSection(),
  };
}

String _titleOf(_Section s) => switch (s) {
  _Section.account => 'アカウント',
  _Section.security => '暗号化とデバイス',
  _Section.chat => 'チャット',
  _Section.voice => '音声',
  _Section.notifications => '通知',
  _Section.about => 'このアプリについて',
};

class _Nav extends StatelessWidget {
  const _Nav({required this.selected, required this.onSelect});
  final _Section selected;
  final ValueChanged<_Section> onSelect;

  @override
  Widget build(BuildContext context) {
    const icons = {
      _Section.account: Icons.person_outline,
      _Section.security: Icons.lock_outline,
      _Section.chat: Icons.chat_bubble_outline,
      _Section.voice: Icons.mic_none,
      _Section.notifications: Icons.notifications_none,
      _Section.about: Icons.info_outline,
    };
    return Material(
      type: MaterialType.transparency,
      child: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          for (final s in _Section.values)
            ListTile(
              selected: s == selected,
              selectedTileColor: MvColors.accentSurface,
              selectedColor: MvColors.accentText,
              shape: const RoundedRectangleBorder(borderRadius: MvRadius.brMd),
              leading: Icon(icons[s], size: 20),
              title: Text(_titleOf(s), style: const TextStyle(fontSize: 13.5)),
              onTap: () => onSelect(s),
            ),
        ],
      ),
    );
  }
}

class _AccountSection extends ConsumerStatefulWidget {
  const _AccountSection();

  @override
  ConsumerState<_AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends ConsumerState<_AccountSection> {
  final _name = TextEditingController();
  bool _loaded = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final client = ref.watch(clientProvider);
    return FutureBuilder<Profile>(
      future: client.fetchOwnProfile(),
      builder: (context, snap) {
        if (snap.hasData && !_loaded) {
          _loaded = true;
          _name.text = snap.data!.displayName ?? '';
        }
        return ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Row(
              children: [
                MvAvatar(
                  name: snap.data?.displayName ?? client.userID ?? '?',
                  seed: client.userID ?? '',
                  mxc: snap.data?.avatarUrl,
                  size: 64,
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(snap.data?.displayName ?? '', style: MvText.header.copyWith(fontSize: 18)),
                      Text(client.userID ?? '', style: MvText.handle.copyWith(fontSize: 12)),
                      Text('デバイス: ${client.deviceName ?? ''} (${client.deviceID ?? ''})', style: MvText.dim),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            const Text('表示名', style: MvText.section),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: TextField(controller: _name)),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: () => unawaited(runUiAction(context, () async {
                    await client.setProfileField(UserId(client.userID!), 'displayname', {
                      'displayname': _name.text.trim(),
                    });
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('変更しました')));
                    }
                  }, errorMessage: '表示名を変更できませんでした')),
                  child: const Text('保存'),
                ),
              ],
            ),
            const SizedBox(height: 32),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: MvColors.danger,
                side: const BorderSide(color: MvColors.danger),
              ),
              onPressed: () => confirmLogout(context, client),
              icon: const Icon(Icons.logout),
              label: const Text('ログアウト'),
            ),
          ],
        );
      },
    );
  }
}

class _SecuritySection extends ConsumerWidget {
  const _SecuritySection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final client = ref.watch(clientProvider);
    final infoAsync = ref.watch(cryptoSetupInfoProvider);
    final info = infoAsync.value;
    final s = info?.status;
    final label = switch (s) {
      CryptoSetupStatus.ready when info!.hasKeyBackup =>
        ('このデバイスは検証済みで、鍵のバックアップが有効です', MvColors.accentBright, Icons.verified_user),
      CryptoSetupStatus.ready =>
        ('このデバイスは検証済みです（鍵のバックアップは未設定）', MvColors.accentBright, Icons.verified_user),
      CryptoSetupStatus.needsRestore => ('このデバイスは未検証です', MvColors.warning, Icons.gpp_maybe_outlined),
      CryptoSetupStatus.notInitialized => ('暗号化の鍵がまだ設定されていません', MvColors.warning, Icons.gpp_maybe_outlined),
      CryptoSetupStatus.unavailable => ('暗号化ライブラリを読み込めません', MvColors.danger, Icons.error_outline),
      null => ('確認しています…', MvColors.textMuted, Icons.hourglass_empty),
    };
    final devices = client.userDeviceKeys[client.userID]?.deviceKeys.values.toList() ?? [];
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Row(
          children: [
            Icon(label.$3, color: label.$2),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label.$1,
                style: TextStyle(color: label.$2, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            if (info != null && s != CryptoSetupStatus.ready && s != CryptoSetupStatus.unavailable)
              FilledButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => Dialog(
                    backgroundColor: Colors.transparent,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: BootstrapWizard(info: info, asPage: false),
                    ),
                  ),
                ),
                child: const Text('設定する'),
              ),
            if (s == CryptoSetupStatus.ready)
              OutlinedButton(
                onPressed: () async {
                  try {
                    final ok = await startSelfVerification(context, client);
                    if (ok) ref.invalidate(cryptoSetupInfoProvider);
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('$e')),
                      );
                    }
                  }
                },
                child: const Text('他のデバイスを検証'),
              ),
          ],
        ),
        const SizedBox(height: 28),
        const Text('自分のデバイス', style: MvText.section),
        const SizedBox(height: 8),
        for (final d in devices)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              d.verified ? Icons.verified_user : Icons.devices_other,
              color: d.verified ? MvColors.accentBright : MvColors.textMuted,
            ),
            title: Text(d.deviceDisplayName ?? d.deviceId ?? '', style: const TextStyle(fontSize: 13.5)),
            subtitle: Text('${d.deviceId}${d.deviceId == client.deviceID ? '（このデバイス）' : ''}', style: MvText.handle),
            trailing: d.verified || d.deviceId == client.deviceID
                ? null
                : TextButton(
                    onPressed: () => unawaited(runUiAction(context, () async {
                      final v = await d.startVerification();
                      if (context.mounted) {
                        final ok = await showVerificationDialog(context, v);
                        if (ok) ref.invalidate(cryptoSetupInfoProvider);
                      }
                    }, errorMessage: '検証を開始できませんでした')),
                    child: const Text('検証'),
                  ),
          ),
      ],
    );
  }
}

class _ChatSection extends ConsumerWidget {
  const _ChatSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(chatSettingsProvider).value ?? const ChatSettings();
    final n = ref.read(chatSettingsProvider.notifier);

    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const Text('メッセージ送信キー', style: MvText.section),
        const SizedBox(height: 10),
        for (final mode in SendKeyMode.values)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Semantics(
              checked: s.sendKeyMode == mode,
              inMutuallyExclusiveGroup: true,
              child: Material(
                color: s.sendKeyMode == mode
                    ? MvColors.accentSurface.withValues(alpha: 0.45)
                    : MvColors.cardRaised,
                shape: RoundedRectangleBorder(
                  borderRadius: MvRadius.brLg,
                  side: BorderSide(
                    color: s.sendKeyMode == mode
                        ? MvColors.accent
                        : MvColors.border,
                  ),
                ),
                child: InkWell(
                  key: Key('settings.sendKey.${mode.name}'),
                  borderRadius: MvRadius.brLg,
                  onTap: () => unawaited(
                    n.change((cur) => cur.copyWith(sendKeyMode: mode)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                    child: Row(
                      children: [
                        Icon(
                          s.sendKeyMode == mode
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          size: 20,
                          color: s.sendKeyMode == mode
                              ? MvColors.accentBright
                              : MvColors.textMuted,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(mode.label, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(mode.description, style: MvText.handle),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        const Text(
          '日本語などの IME 変換中は、変換確定の Enter で送信されません。',
          style: MvText.dim,
        ),
      ],
    );
  }
}

class _AboutSection extends StatelessWidget {
  const _AboutSection();

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      const Text(AppConfig.appName, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
      const SizedBox(height: 8),
      const Text('Discord 風の Matrix クライアント（チャット・音声通話）。', style: MvText.dim),
      const SizedBox(height: 16),
      const Text('ライセンス: AGPL-3.0-or-later', style: TextStyle(fontSize: 13)),
      const SizedBox(height: 4),
      const Text('matrix Dart SDK（AGPL-3.0）、livekit_client（Apache-2.0）ほかを使用しています。', style: MvText.dim),
      const SizedBox(height: 16),
      OutlinedButton(
        onPressed: () => showLicensePage(context: context, applicationName: AppConfig.appName),
        child: const Text('オープンソースライセンス'),
      ),
    ],
  );
}

class _NotificationSection extends ConsumerWidget {
  const _NotificationSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(notificationSettingsProvider).value ?? const NotificationSettings();
    final n = ref.read(notificationSettingsProvider.notifier);
    Widget toggle(String title, String sub, bool value, NotificationSettings Function(bool) f, {bool enabled = true}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: MvCard(
            shadow: false,
            color: MvColors.cardRaised,
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: TextStyle(fontSize: 13, color: enabled ? null : MvColors.textMuted)),
                      Text(sub, style: MvText.handle),
                    ],
                  ),
                ),
                Switch(value: value, onChanged: enabled ? (v) => unawaited(n.change((_) => f(v))) : null),
              ],
            ),
          ),
        );
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        toggle('通知を表示', '新着メッセージをデスクトップ / 端末の通知で知らせます', s.enabled, (v) => s.copyWith(enabled: v)),
        toggle(
          'メンションと DM だけ',
          'グループのチャンネルは @メンションされたときだけ通知します',
          s.mentionsAndDmsOnly,
          (v) => s.copyWith(mentionsAndDmsOnly: v),
          enabled: s.enabled,
        ),
        toggle('通知音', '通知と一緒に音を鳴らします', s.playSound, (v) => s.copyWith(playSound: v), enabled: s.enabled),
        if (isDesktop)
          toggle(
            '閉じるとトレイに格納',
            'ウィンドウを閉じてもアプリと通話を続けます（終了はトレイのメニューから）',
            s.closeToTray,
            (v) => s.copyWith(closeToTray: v),
          ),
        const SizedBox(height: 8),
        const Text('表示中のチャンネルにフォーカスがあるときは通知しません。', style: MvText.dim),
      ],
    );
  }
}
