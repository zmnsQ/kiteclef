import 'dart:io';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'account.dart';
import 'design.dart';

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
      invite = TextEditingController();
  late final endpoint = TextEditingController(text: widget.account.server);
  late final device = TextEditingController(
    text: widget.account.name.isEmpty
        ? (Platform.isAndroid ? 'Android 手机' : 'iPhone')
        : widget.account.name,
  );
  bool register = false, busy = false, visible = false;
  late String error = widget.initialError ?? '';
  @override
  void dispose() {
    for (final c in [user, pass, invite, endpoint, device]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> settings() async {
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
  }

  Future<void> submit() async {
    if (busy) return;
    if (endpoint.text.trim().isEmpty) {
      await settings();
      if (!mounted || endpoint.text.trim().isEmpty) return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await widget.account.login(
        endpoint: endpoint.text,
        user: user.text,
        password: pass.text,
        deviceName: device.text,
        register: register,
        inviteCode: invite.text.trim(),
      );
      TextInput.finishAutofillContext();
    } catch (e) {
      if (mounted) setState(() => error = friendly(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 24),
            children: [
              Row(
                children: [
                  const BrandArtwork('kiteclef_logo_mark_alpha', size: 34),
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
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: AspectRatio(
                  aspectRatio: 2.05,
                  child: Image.asset(
                    'assets/login_hero.png',
                    fit: BoxFit.cover,
                    cacheWidth: 1100,
                    excludeFromSemantics: true,
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Text(
                register ? '创建工作空间' : '连接你的设备',
                style: const TextStyle(
                  fontSize: 27,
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
                AutofillGroup(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(value: false, label: Text('登录')),
                          ButtonSegment(value: true, label: Text('注册')),
                        ],
                        selected: {register},
                        showSelectedIcon: false,
                        onSelectionChanged: busy
                            ? null
                            : (v) => setState(() {
                                register = v.single;
                                error = '';
                              }),
                      ),
                      const SizedBox(height: 21),
                      TextField(
                        controller: user,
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
                            onPressed: () => setState(() => visible = !visible),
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
                      if (error.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            error,
                            style: const TextStyle(color: Color(0xffa5352c)),
                          ),
                        ),
                      const SizedBox(height: 19),
                      FilledButton.icon(
                        onPressed: busy ? null : submit,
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
                            : const Icon(Icons.arrow_forward_rounded, size: 18),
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
  );
}
