import 'dart:async';
import 'dart:io';
import '../core/native/device_name.dart';
import '../core/protocol/mobile_client.dart' show ProtocolException, Json;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'account.dart';
import 'android_glass.dart';
import 'design.dart';
import 'flat_art.dart' show AuthHeroArt;
import 'login_mfa.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.account, this.initialError});
  final Account account;
  final String? initialError;
  @override
  State<LoginPage> createState() => _LoginState();
}

class _LoginState extends State<LoginPage> {
  late final user = TextEditingController(text: widget.account.email),
      pass = TextEditingController(),
      invite = TextEditingController(),
      code = TextEditingController();
  late final endpoint = TextEditingController(text: widget.account.server);
  late final device = TextEditingController(
    text: widget.account.name.isEmpty
        ? (Platform.isAndroid ? 'Android 手机' : 'iPhone')
        : widget.account.name,
  );
  bool register = false, busy = false, visible = false;
  bool _editedDeviceName = false;
  Future<void>? _deviceNameRead;
  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid && isGenericAndroidName(device.text)) {
      _deviceNameRead = _loadDeviceName();
    }
  }

  Future<void> _loadDeviceName() async {
    final systemName = await readAndroidDeviceName();
    if (mounted && !_editedDeviceName && systemName != null) {
      device.text = systemName;
    }
  }

  late String error = widget.initialError ?? '';
  Json? instance;
  int instanceRequest = 0;
  bool loadingInstance = false;
  String codeNotice = '';
  final sending = <(String, String)>{};
  final remaining = <(String, String), int>{};
  final timers = <(String, String), Timer>{};
  (String, String) get destination =>
      (endpoint.text.trim(), user.text.trim().toLowerCase());
  bool get requiresCode => instance?['registration_email_verification'] == true;
  bool get invitationMode => instance?['registration_mode'] == 'invite';
  bool get registrationReady =>
      instance != null && instance?['registration_mode'] != 'closed';

  Future<void> checkRegistration() async {
    final request = ++instanceRequest;
    setState(() {
      instance = null;
      loadingInstance = true;
      error = codeNotice = '';
      code.clear();
    });
    try {
      final result = await widget.account.registrationInstance(
        endpoint.text.trim(),
      );
      if (!mounted || request != instanceRequest) return;
      setState(() {
        instance = result;
        loadingInstance = false;
        if (!registrationReady) error = '此服务已关闭注册';
      });
    } catch (e) {
      if (!mounted || request != instanceRequest) return;
      setState(() {
        loadingInstance = false;
        error = '无法读取注册设置。${friendly(e)}';
      });
    }
  }

  void switchMode(bool next) {
    if (next == register) return;
    setState(() {
      register = next;
      instanceRequest++;
      instance = null;
      loadingInstance = false;
      error = codeNotice = '';
      code.clear();
    });
    if (next) unawaited(checkRegistration());
  }

  void cooldown((String, String) target, int seconds) {
    if (seconds <= 0) return;
    remaining[target] = seconds;
    timers.remove(target)?.cancel();
    timers[target] = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(() {
        final left = seconds - timer.tick;
        if (left > 0) {
          remaining[target] = left;
        } else {
          remaining.remove(target);
          timers.remove(target)?.cancel();
        }
      });
    });
  }

  Future<void> sendCode() async {
    final target = destination, request = instanceRequest;
    if (!register ||
        !requiresCode ||
        sending.contains(target) ||
        remaining.containsKey(target)) {
      return;
    }
    if (!RegExp(r'^[^@\s<>]+@[^@\s<>]+$').hasMatch(target.$2)) {
      setState(() => error = '请输入有效邮箱地址');
      return;
    }
    if (invitationMode && invite.text.trim().isEmpty) {
      setState(() => error = '请先填写此服务的邀请码');
      return;
    }
    setState(() {
      sending.add(target);
      error = codeNotice = '';
    });
    try {
      final seconds = await widget.account.requestRegistrationCode(
        target.$1,
        target.$2,
        inviteCode: invitationMode ? invite.text.trim() : null,
      );
      if (!mounted) return;
      cooldown(target, seconds);
      if (request == instanceRequest && target == destination) {
        codeNotice = '验证码已发送，请查收邮箱';
      }
    } catch (e) {
      if (mounted && request == instanceRequest && target == destination) {
        error = switch (e) {
          ProtocolException(code: 'RATE_LIMITED') => '验证码请求过于频繁，请稍后再试',
          ProtocolException(code: 'FORBIDDEN') => '无法发送验证码，请检查邀请码和注册设置',
          ProtocolException(code: 'INVALID_MESSAGE') ||
          FormatException() => '请检查邮箱地址和邀请码',
          _ => friendly(e),
        };
      }
    } finally {
      if (mounted) setState(() => sending.remove(target));
    }
  }

  @override
  void dispose() {
    for (final timer in timers.values) {
      timer.cancel();
    }
    for (final c in [user, pass, invite, code, endpoint, device]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> settings() async {
    final previous = endpoint.text.trim();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(
          22,
          0,
          22,
          MediaQuery.viewInsetsOf(ctx).bottom +
              MediaQuery.paddingOf(ctx).bottom +
              24,
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '连接设置',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 20),
              TextField(
                controller: endpoint,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: '控制服务地址',
                  hintText: 'https://desk.example.com/v1',
                  prefixIcon: Icon(Icons.dns_outlined),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: device,
                onChanged: (_) => _editedDeviceName = true,
                maxLength: 64,
                decoration: const InputDecoration(
                  labelText: '本机名称',
                  prefixIcon: Icon(Icons.phone_iphone_rounded),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    setState(() {});
                  },
                  child: const Text('使用此设置'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (previous != endpoint.text.trim()) invite.clear();
    if (previous != endpoint.text.trim() && register) {
      await checkRegistration();
    } else {
      setState(() {});
    }
  }

  Future<void> submit() async {
    if (busy || (register && !registrationReady)) return;
    if (register &&
        requiresCode &&
        !RegExp(r'^[0-9]{6}$').hasMatch(code.text)) {
      setState(() => error = '请输入 6 位邮箱验证码');
      return;
    }
    if (endpoint.text.trim().isEmpty) {
      await settings();
      if (!mounted || endpoint.text.trim().isEmpty) return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    final account = widget.account;
    try {
      await _deviceNameRead;
      if (!mounted) return;
      await account.login(
        endpoint: endpoint.text,
        user: user.text,
        password: pass.text,
        deviceName: device.text,
        register: register,
        inviteCode: invite.text.trim(),
        emailCode: register && requiresCode ? code.text : null,
      );
      if (account.loginChallenge == null) {
        if (account.identity != null) TextInput.finishAutofillContext();
      } else if (mounted) {
        // Registration has succeeded once the subsequent login reaches MFA.
        register = false;
        code.clear();
        codeNotice = '';
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => error =
              register &&
                  requiresCode &&
                  e is ProtocolException &&
                  e.code == 'FORBIDDEN'
              ? (invitationMode ? '验证码无效或已过期，请检查验证码和邀请码' : '验证码无效或已过期，请重新输入或获取')
              : friendly(e),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AutofillGroup(
    onDisposeAction: AutofillContextAction.cancel,
    child: ListenableBuilder(
      listenable: widget.account,
      builder: (context, _) {
        final challenge = widget.account.loginChallenge;
        if (challenge == null) return credentials(context);
        return LoginMfaPage(
          key: ObjectKey(widget.account),
          account: widget.account,
          challenge: challenge,
          onLoginFailed: (message) => setState(() => error = message),
        );
      },
    ),
  );

  Widget credentials(BuildContext context) => Scaffold(
    body: androidGlassBackdrop(
      SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: androidGlassEnabled
                  ? const EdgeInsets.fromLTRB(16, 8, 16, 16)
                  : const EdgeInsets.fromLTRB(22, 18, 22, 24),
              children: [
                Row(
                  children: [
                    BrandArtwork(
                      'kiteclef_logo_mark_alpha',
                      size: androidGlassEnabled ? 26 : 34,
                    ),
                    const SizedBox(width: 9),
                    const Text(
                      '筝序 · Kiteclef',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -.7,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: '连接设置',
                      onPressed: busy ? null : settings,
                      icon: const Icon(Icons.tune_rounded),
                    ),
                  ],
                ),
                if (!androidGlassEnabled) ...[
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(20),
                    child: const AspectRatio(
                      aspectRatio: 2.05,
                      child: AuthHeroArt(),
                    ),
                  ),
                ],
                SizedBox(height: androidGlassEnabled ? 9 : 18),
                Text(
                  register ? '创建工作空间' : '连接你的设备',
                  style: TextStyle(
                    fontSize: androidGlassEnabled ? 22 : 27,
                    fontWeight: FontWeight.w700,
                    color: ink,
                    letterSpacing: -.8,
                  ),
                ),
                const SizedBox(height: 3),
                const Text(
                  '远程桌面与游戏串流',
                  style: TextStyle(fontSize: 13, color: muted),
                ),
                const SizedBox(height: 14),
                Panel(
                  padding: androidGlassEnabled
                      ? EdgeInsets.zero
                      : const EdgeInsets.all(18),
                  AutofillGroup(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (androidGlassEnabled)
                          AndroidGlassTabs(
                            key: const Key('android-auth-tabs'),
                            labels: const ['登录', '注册'],
                            selected: register ? 1 : 0,
                            onSelected: busy ? null : (i) => switchMode(i == 1),
                          )
                        else
                          SegmentedButton<bool>(
                            segments: const [
                              ButtonSegment(value: false, label: Text('登录')),
                              ButtonSegment(value: true, label: Text('注册')),
                            ],
                            selected: {register},
                            showSelectedIcon: false,
                            onSelectionChanged: busy
                                ? null
                                : (v) => switchMode(v.single),
                          ),
                        SizedBox(height: androidGlassEnabled ? 10 : 21),
                        TextField(
                          controller: user,
                          onChanged: register
                              ? (_) => setState(() {
                                  code.clear();
                                  error = codeNotice = '';
                                })
                              : null,
                          enabled: !busy,
                          autofillHints: const [AutofillHints.username],
                          keyboardType: TextInputType.emailAddress,
                          autocorrect: false,
                          decoration: const InputDecoration(
                            labelText: '邮箱',
                            prefixIcon: Icon(Icons.alternate_email_rounded),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: pass,
                          enabled: !busy,
                          autofillHints: [
                            register
                                ? AutofillHints.newPassword
                                : AutofillHints.password,
                          ],
                          obscureText: !visible,
                          enableSuggestions: false,
                          autocorrect: false,
                          onSubmitted: (_) => submit(),
                          decoration: InputDecoration(
                            labelText: '密码',
                            prefixIcon: const Icon(Icons.lock_outline_rounded),
                            suffixIcon: IconButton(
                              tooltip: visible ? '隐藏密码' : '显示密码',
                              icon: Icon(
                                visible
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                              onPressed: () =>
                                  setState(() => visible = !visible),
                            ),
                          ),
                        ),
                        if (register) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: invite,
                            decoration: const InputDecoration(
                              labelText: '邀请码（如服务端要求）',
                            ),
                          ),
                        ],
                        if (register && loadingInstance)
                          const LinearProgressIndicator(),
                        if (register && !loadingInstance && instance == null)
                          TextButton(
                            onPressed: checkRegistration,
                            child: const Text('重新读取注册设置'),
                          ),
                        if (register && requiresCode) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: code,
                            enabled: !busy,
                            autofillHints: const [AutofillHints.oneTimeCode],
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly,
                              LengthLimitingTextInputFormatter(6),
                            ],
                            decoration: InputDecoration(
                              labelText: '邮箱验证码',
                              hintText: '6 位数字',
                              suffixIcon: TextButton(
                                onPressed:
                                    busy ||
                                        sending.contains(destination) ||
                                        remaining.containsKey(destination)
                                    ? null
                                    : sendCode,
                                child: Text(
                                  sending.contains(destination)
                                      ? '发送中…'
                                      : remaining.containsKey(destination)
                                      ? '${remaining[destination]} 秒后重发'
                                      : '获取验证码',
                                ),
                              ),
                            ),
                          ),
                          if (codeNotice.isNotEmpty)
                            Semantics(
                              liveRegion: true,
                              child: Text(codeNotice),
                            ),
                        ],
                        if (error.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              error,
                              style: const TextStyle(color: accentInk),
                            ),
                          ),
                        const SizedBox(height: 19),
                        FilledButton.icon(
                          onPressed: busy || (register && !registrationReady)
                              ? null
                              : submit,
                          label: Text(
                            busy
                                ? '正在连接…'
                                : register
                                ? '注册并登录'
                                : '登录',
                          ),
                          icon: busy
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(
                                  Icons.arrow_forward_rounded,
                                  size: 18,
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                TextButton.icon(
                  onPressed: busy ? null : settings,
                  icon: const Icon(Icons.dns_outlined, size: 16),
                  label: Text(
                    Uri.tryParse(endpoint.text)?.host.isNotEmpty == true
                        ? Uri.parse(endpoint.text).host
                        : '配置控制服务地址',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
