import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'registration.dart';

final _accountDialogs = Expando<Future<bool>>();

bool _visiting(DeskController d) =>
    d.invite != null || d.connecting || d.sid != null;

/// Successful sign-in returns to the same workspace and tab.
Future<bool> showAccountLogin(BuildContext context, DeskController d) {
  if (d.signedIn) return Future.value(true);
  if (_visiting(d)) {
    message(context, '请先结束本次访问，再切换账号。');
    return Future.value(false);
  }
  final pending = _accountDialogs[d];
  if (pending != null) return pending;
  final result =
      showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => LoginPage(d),
      ).then((ok) => ok == true && d.signedIn).whenComplete(() {
        _accountDialogs[d] = null;
      });
  _accountDialogs[d] = result;
  return result;
}

Future<void> showConnectionSettings(
  BuildContext context,
  DeskController d,
) async {
  if (_visiting(d)) {
    message(context, '请先结束本次访问，再更改连接设置。');
    return;
  }
  final before = (
    d.config.server,
    d.config.ca,
    d.config.name,
    d.config.executable,
    d.config.source,
    d.config.inputBackend,
  );
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) =>
        _ServerDialog(d.config, allowed: () => !_visiting(d) && !d.busy),
  );
  final after = (
    d.config.server,
    d.config.ca,
    d.config.name,
    d.config.executable,
    d.config.source,
    d.config.inputBackend,
  );
  if (saved == true &&
      !d.signedIn &&
      d.config.bidirectional &&
      (after != before || d.guestError != null)) {
    await d.startGuest(force: true);
  }
}

class LoginPage extends StatefulWidget {
  const LoginPage(this.d, {super.key});
  final DeskController d;
  @override
  State<LoginPage> createState() => _LoginState();
}

class _LoginState extends State<LoginPage> {
  late final mail = TextEditingController(text: widget.d.config.email);
  late final password = TextEditingController(text: widget.d.config.password);
  final form = GlobalKey<FormState>();
  bool show = false, submitting = false;

  @override
  void dispose() {
    mail.dispose();
    password.dispose();
    super.dispose();
  }

  String loginError(String raw) {
    if (raw.contains('UNAUTHENTICATED')) return '邮箱或密码不正确，请重新输入。';
    if (raw.contains('RATE_LIMITED')) return '尝试次数过多，请稍后再试。';
    if (raw.contains('CONFLICT')) return '请先结束来访，再重新登录。';
    return '登录失败，请检查账号和连接设置。';
  }

  Future<void> login() async {
    if (submitting || !form.currentState!.validate()) return;
    final d = widget.d;
    if (_visiting(d)) {
      message(context, '请先结束本次访问，再切换账号。');
      return;
    }
    final route = ModalRoute.of(context);
    setState(() => submitting = true);
    d.config
      ..email = mail.text.trim()
      ..password = password.text;
    try {
      await d.login();
      if (!mounted) return;
      if (d.signedIn) {
        final navigator = Navigator.of(context);
        if (route != null && !route.isCurrent) {
          navigator.removeRoute(route, true);
        } else {
          navigator.pop(true);
        }
      } else if (d.error != null) {
        await showError(loginError(d.error!));
      }
    } catch (e) {
      if (mounted) await showError(loginError(e.toString()));
    } finally {
      if (!d.signedIn) d.config.password = '';
      if (mounted) setState(() => submitting = false);
    }
  }

  Future<void> showError(String text) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const Key('account-login-error'),
      title: const Text('未能登录'),
      content: Text(text),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('返回登录'),
        ),
      ],
    ),
  );

  Future<void> register() async {
    final email = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RegistrationDialog(widget.d, initialEmail: mail.text),
    );
    if (!mounted || email == null) return;
    mail.text = email;
    password.clear();
    message(context, '账号已创建，请输入密码登录');
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !submitting,
    child: AlertDialog(
      key: const Key('account-dialog'),
      scrollable: true,
      icon: const Align(
        alignment: Alignment.centerLeft,
        child: StudioGraphic(
          'brand',
          size: 43,
          fallback: Icons.devices_rounded,
        ),
      ),
      title: const Text('登录工作台'),
      content: SizedBox(
        width: 320,
        child: Form(
          key: form,
          child: AutofillGroup(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Field(
                  '邮箱',
                  TextFormField(
                    key: const Key('email'),
                    controller: mail,
                    enabled: !submitting,
                    autofocus: true,
                    autofillHints: const [AutofillHints.username],
                    keyboardType: TextInputType.emailAddress,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      hintText: 'name@example.com',
                    ),
                    validator: (v) =>
                        (v ?? '').trim().contains('@') ? null : '请填写账号邮箱',
                  ),
                ),
                Field(
                  '密码',
                  TextFormField(
                    key: const Key('password'),
                    controller: password,
                    enabled: !submitting,
                    obscureText: !show,
                    autofillHints: const [AutofillHints.password],
                    onFieldSubmitted: (_) => login(),
                    validator: (v) => (v ?? '').isNotEmpty ? null : '请输入密码',
                    decoration: InputDecoration(
                      hintText: '输入密码',
                      suffixIcon: IconButton(
                        tooltip: show ? '隐藏密码' : '显示密码',
                        onPressed: () => setState(() => show = !show),
                        icon: Icon(
                          show
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          size: 17,
                        ),
                      ),
                    ),
                  ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TextButton(
                      key: const Key('open-registration'),
                      onPressed: submitting ? null : register,
                      child: const Text('注册账号'),
                    ),
                    TextButton.icon(
                      onPressed: submitting
                          ? null
                          : () => showConnectionSettings(context, widget.d),
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: const Text('连接设置'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('account-cancel'),
          onPressed: submitting ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('login'),
          onPressed: submitting ? null : login,
          child: Text(submitting ? '正在登录…' : '登录'),
        ),
      ],
    ),
  );
}

class _ServerDialog extends StatefulWidget {
  const _ServerDialog(this.config, {required this.allowed});
  final NodeConfig config;
  final bool Function() allowed;
  @override
  State<_ServerDialog> createState() => _ServerState();
}

class _ServerState extends State<_ServerDialog> {
  late final server = TextEditingController(text: widget.config.server),
      name = TextEditingController(text: widget.config.name),
      ca = TextEditingController(text: widget.config.ca),
      binary = TextEditingController(text: widget.config.executable);
  late String source = widget.config.source, input = widget.config.inputBackend;
  final form = GlobalKey<FormState>();
  bool advanced = false;
  @override
  void dispose() {
    for (final c in [server, name, ca, binary]) {
      c.dispose();
    }
    super.dispose();
  }

  Widget path(TextEditingController controller) => TextFormField(
    controller: controller,
    decoration: InputDecoration(
      suffixIcon: IconButton(
        tooltip: '选择文件',
        icon: const Icon(Icons.folder_open_outlined, size: 17),
        onPressed: () async {
          final f = await openFile();
          if (f != null && mounted) controller.text = f.path;
        },
      ),
    ),
  );
  void save() {
    if (!widget.allowed()) {
      message(context, '请先结束本次访问，再保存连接设置。');
      return;
    }
    if (!form.currentState!.validate()) return;
    widget.config
      ..server = server.text.trim()
      ..name = name.text.trim()
      ..ca = ca.text.trim()
      ..executable = binary.text.trim()
      ..source = source
      ..inputBackend = input;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('连接设置'),
    scrollable: true,
    content: SizedBox(
      width: 380,
      child: Form(
        key: form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Field(
              '服务器地址',
              TextFormField(
                key: const Key('server'),
                controller: server,
                decoration: const InputDecoration(
                  hintText: 'https://desk.example.com/v1',
                ),
                validator: (v) {
                  final u = Uri.tryParse((v ?? '').trim());
                  final ok =
                      u != null &&
                      u.host.isNotEmpty &&
                      u.userInfo.isEmpty &&
                      u.query.isEmpty &&
                      u.fragment.isEmpty &&
                      u.path.replaceFirst(RegExp(r'/$'), '').endsWith('/v1') &&
                      (u.scheme == 'https' ||
                          (u.scheme == 'http' &&
                              [
                                'localhost',
                                '127.0.0.1',
                                '::1',
                              ].contains(u.host)));
                  return ok ? null : '请输入以 /v1 结尾的 HTTPS 地址';
                },
              ),
            ),
            Field(
              '本机名称',
              TextFormField(
                controller: name,
                validator: (v) =>
                    (v ?? '').trim().isNotEmpty ? null : '请输入本机名称',
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => advanced = !advanced),
                icon: Icon(
                  advanced ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                ),
                label: const Text('高级选项'),
              ),
            ),
            if (advanced) ...[
              Field('私有 CA 证书', path(ca)),
              Field('自定义节点程序', path(binary)),
              if (Platform.isMacOS || Platform.isWindows) ...[
                Field(
                  '画面来源',
                  DropdownButtonFormField<String>(
                    initialValue: source,
                    items: const [
                      DropdownMenuItem(value: 'screen', child: Text('本机屏幕')),
                      DropdownMenuItem(value: 'synthetic', child: Text('测试画面')),
                    ],
                    onChanged: (v) => setState(() => source = v!),
                  ),
                ),
                Field(
                  '远程输入',
                  DropdownButtonFormField<String>(
                    initialValue: input,
                    items: const [
                      DropdownMenuItem(value: 'os', child: Text('控制本机键盘与鼠标')),
                      DropdownMenuItem(value: 'echo', child: Text('仅回显')),
                    ],
                    onChanged: (v) => setState(() => input = v!),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: save, child: const Text('保存')),
    ],
  );
}
