import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart'
    show TextInput, FilteringTextInputFormatter;
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'flat_art.dart';
import 'registration.dart';

final _accountDialogs = Expando<Future<bool>>();

bool _visiting(DeskController d) =>
    d.invite != null || d.connecting || d.sid != null;

/// Successful sign-in returns to the same workspace and tab.
Future<bool> showAccountLogin(BuildContext context, DeskController d) {
  if (d.signedIn) return Future.value(true);
  if (d.recoveringAccount) {
    if (d.accountRecovery == AccountRecovery.offline) {
      unawaited(d.restoreOrStartGuest());
    }
    message(context, d.accountStatus);
    return Future.value(false);
  }
  if (_visiting(d)) {
    message(context, '请先结束本次访问，再切换账号。', kind: NoticeKind.warning);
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
  DeskController d, {
  VoidCallback? onServiceChanged,
}) async {
  if (_visiting(d)) {
    message(context, '请先结束本次访问，再更改连接设置。', kind: NoticeKind.warning);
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
  if (saved == true && (before.$1 != after.$1 || before.$2 != after.$2)) {
    // A new address or trust root must receive freshly entered credentials.
    d.config.password = '';
    onServiceChanged?.call();
  }
  if (saved == true &&
      !d.signedIn &&
      d.config.bidirectional &&
      (after != before || d.guestError != null)) {
    if (after != before && d.recoveringAccount) {
      await d.disconnectIdentity();
      await d.restoreOrStartGuest();
    } else {
      await d.startGuest(force: true);
    }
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
  final code = TextEditingController();
  Timer? cooldown;
  int seconds = 0;
  bool remember = true;
  String? verificationError;
  final form = GlobalKey<FormState>();
  bool show = false, submitting = false, registration = false;
  bool creating = false, justRegistered = false;
  // The form moves between the split and stacked layouts when a window resizes.
  // Keep its draft and any in-flight registration attached to the same state.
  var registrationFormKey = GlobalKey();
  bool get busy => submitting || creating;

  @override
  void dispose() {
    cooldown?.cancel();
    code.dispose();
    unawaited(widget.d.cancelLoginChallenge());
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
    if (busy || registration || form.currentState?.validate() != true) return;
    final d = widget.d;
    if (_visiting(d)) {
      message(context, '请先结束本次访问，再切换账号。', kind: NoticeKind.warning);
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
        TextInput.finishAutofillContext();
        final navigator = Navigator.of(context);
        if (route != null && !route.isCurrent) {
          navigator.removeRoute(route, true);
        } else {
          navigator.pop(true);
        }
      } else if (d.loginChallenge case final challenge?) {
        startCooldown(challenge['retry_after']);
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

  void startCooldown(dynamic retry) {
    cooldown?.cancel();
    seconds = retry is int ? retry.clamp(0, 86400) : 60;
    if (seconds == 0) return;
    final duration = seconds;
    cooldown = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(() => seconds = (duration - timer.tick).clamp(0, duration));
      if (seconds == 0) timer.cancel();
    });
  }

  Future<void> challengeAction({required bool resend}) async {
    if (busy || (resend && seconds > 0)) return;
    if (!resend && !RegExp(r'^[0-9]{6}$').hasMatch(code.text)) {
      setState(() => verificationError = '请输入六位数字验证码');
      return;
    }
    final d = widget.d;
    setState(() {
      submitting = true;
      verificationError = null;
    });
    try {
      if (resend) {
        final reply = await d.resendLoginCode();
        if (mounted) startCooldown(reply['retry_after']);
      } else {
        await d.verifyLogin(code.text, remember: remember);
        if (!mounted) return;
        if (d.signedIn) {
          TextInput.finishAutofillContext();
          final route = ModalRoute.of(context);
          if (route != null) Navigator.of(context).removeRoute(route, true);
        } else {
          if (d.verificationRetryAfter case final int retry) {
            startCooldown(retry);
          }
          verificationError = (d.error ?? '').contains('EXPIRED')
              ? '验证码已过期，请返回登录后重试。'
              : '未能验证，请检查验证码或重新登录。';
        }
      }
    } catch (e) {
      if (!mounted) return;
      if (e case RpcFailure(retryAfter: final int retry)) startCooldown(retry);
      verificationError = userActionError(e);
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  Widget verificationForm() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('验证码已发送至 ${widget.d.loginChallenge?['masked_email']}'),
      const SizedBox(height: 16),
      TextField(
        key: const Key('login-email-code'),
        controller: code,
        enabled: !busy,
        autofocus: true,
        maxLength: 6,
        keyboardType: TextInputType.number,
        autofillHints: const [AutofillHints.oneTimeCode],
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        onSubmitted: (_) => challengeAction(resend: false),
        decoration: InputDecoration(
          labelText: '六位验证码',
          errorText: verificationError,
        ),
      ),
      Align(
        alignment: Alignment.centerRight,
        child: TextButton(
          onPressed: busy || seconds > 0
              ? null
              : () => challengeAction(resend: true),
          child: Text(seconds > 0 ? '${seconds}s 后可重发' : '重新发送验证码'),
        ),
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        value: remember,
        title: const Text('记住此设备（30 天内免邮箱二次验证）'),
        onChanged: busy ? null : (v) => setState(() => remember = v == true),
      ),
      FilledButton(
        onPressed: busy ? null : () => challengeAction(resend: false),
        child: const Text('验证并登录'),
      ),
      TextButton(
        onPressed: busy
            ? null
            : () async {
                await widget.d.cancelLoginChallenge();
                if (!mounted) return;
                cooldown?.cancel();
                code.clear();
                setState(() {
                  verificationError = null;
                  remember = true;
                });
              },
        child: const Text('返回修改账号或密码'),
      ),
    ],
  );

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

  void selectRegistration(bool value) {
    if (busy || value == registration) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      registration = value;
      justRegistered = false;
    });
  }

  void registered(String email) {
    if (!mounted) return;
    mail.text = email;
    password.clear();
    setState(() {
      creating = false;
      registration = false;
      justRegistered = true;
      show = false;
    });
  }

  Future<void> settings() async {
    if (busy) return;
    await showConnectionSettings(
      context,
      widget.d,
      onServiceChanged: () {
        if (!mounted) return;
        password.clear();
        setState(() {
          registrationFormKey = GlobalKey();
          show = false;
          justRegistered = false;
        });
      },
    );
  }

  Widget loginForm() => Form(
    key: form,
    child: AutofillGroup(
      onDisposeAction: AutofillContextAction.cancel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (justRegistered)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Semantics(
                liveRegion: true,
                child: const Text(
                  '账号已创建，请输入密码登录。',
                  style: TextStyle(color: primaryInk),
                ),
              ),
            ),
          Field(
            '邮箱',
            TextFormField(
              key: const Key('email'),
              controller: mail,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !busy,
              autofocus: !justRegistered,
              autofillHints: const [AutofillHints.username],
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(hintText: 'name@example.com'),
              validator: (v) =>
                  (v ?? '').trim().contains('@') ? null : '请填写账号邮箱',
            ),
          ),
          Field(
            '密码',
            TextFormField(
              key: const Key('password'),
              controller: password,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !busy,
              autofocus: justRegistered,
              obscureText: !show,
              autofillHints: const [AutofillHints.password],
              onFieldSubmitted: (_) => login(),
              validator: (v) => (v ?? '').isNotEmpty ? null : '请输入密码',
              decoration: InputDecoration(
                hintText: '输入密码',
                suffixIcon: IconButton(
                  tooltip: show ? '隐藏密码' : '显示密码',
                  onPressed: busy ? null : () => setState(() => show = !show),
                  icon: Icon(
                    show
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 44,
            child: FilledButton(
              key: const Key('login'),
              onPressed: busy ? null : login,
              child: Text(submitting ? '正在登录…' : '登录'),
            ),
          ),
        ],
      ),
    ),
  );

  Widget segment(bool register, String label) {
    final selected = registration == register;
    return Expanded(
      child: Semantics(
        selected: selected,
        inMutuallyExclusiveGroup: true,
        child: Material(
          color: selected ? panel : Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(7),
            side: selected ? const BorderSide(color: line) : BorderSide.none,
          ),
          child: InkWell(
            key: Key(register ? 'open-registration' : 'select-login'),
            onTap: busy ? null : () => selectRegistration(register),
            borderRadius: BorderRadius.circular(7),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Center(
                child: Text(
                  label,
                  style: TextStyle(
                    color: selected ? primaryInk : muted,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget formPane(bool wide) => SingleChildScrollView(
    key: ValueKey(registration),
    padding: EdgeInsets.fromLTRB(
      wide ? 32 : 20,
      wide ? 22 : 10,
      wide ? 32 : 20,
      wide ? 24 : 16,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  widget.d.loginChallenge != null
                      ? '邮箱安全验证'
                      : registration
                      ? '创建账号'
                      : '登录筝序',
                  style: TextStyle(
                    fontSize: wide ? 28 : 23,
                    height: 1.25,
                    color: ink,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            IconButton(
              key: const Key('auth-server-settings'),
              tooltip: '服务器设置',
              onPressed: busy || widget.d.loginChallenge != null
                  ? null
                  : settings,
              icon: const Icon(Icons.tune_rounded, size: 19),
            ),
            IconButton(
              key: const Key('account-cancel'),
              tooltip: '关闭账号窗口',
              onPressed: busy ? null : () => Navigator.pop(context, false),
              icon: const Icon(Icons.close, size: 19),
            ),
          ],
        ),
        SizedBox(height: wide ? 14 : 4),
        if (widget.d.loginChallenge == null)
          DecoratedBox(
            decoration: BoxDecoration(
              color: panel2,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Padding(
              padding: const EdgeInsets.all(3),
              child: Row(children: [segment(false, '登录'), segment(true, '注册')]),
            ),
          ),
        SizedBox(height: wide ? 22 : 13),
        if (widget.d.loginChallenge != null)
          verificationForm()
        else if (registration)
          RegistrationForm(
            key: registrationFormKey,
            controller: widget.d,
            initialEmail: mail.text,
            onBusy: (v) => setState(() => creating = v),
            onCreated: registered,
            onBack: () => selectRegistration(false),
          )
        else
          loginForm(),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Dialog(
      key: const Key('account-dialog'),
      constraints: const BoxConstraints(maxWidth: 896),
      insetPadding: EdgeInsets.symmetric(
        horizontal: MediaQuery.sizeOf(context).width < 500 ? 12 : 24,
        vertical: 12,
      ),
      clipBehavior: Clip.antiAlias,
      backgroundColor: panel,
      child: LayoutBuilder(
        builder: (_, limits) {
          final wide = limits.maxWidth >= 708;
          if (wide) {
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 548),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Expanded(flex: 11, child: _AuthArtwork()),
                  const VerticalDivider(width: 1, thickness: 1),
                  Expanded(flex: 10, child: Align(child: formPane(true))),
                ],
              ),
            );
          }
          return ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (limits.maxHeight >= 410) const _AuthArtwork(compact: true),
                Flexible(child: formPane(false)),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class _AuthArtwork extends StatelessWidget {
  const _AuthArtwork({this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    const image = AuthHeroArt(key: Key('auth-hero'));
    if (compact) {
      return Container(
        height: 82,
        color: const Color(0xfff4f6fa),
        child: Row(
          children: [
            const Expanded(
              child: Padding(
                padding: EdgeInsets.only(left: 20, right: 5),
                child: FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Brand(),
                ),
              ),
            ),
            const SizedBox(width: 136, child: image),
          ],
        ),
      );
    }
    return ColoredBox(
      color: const Color(0xfff4f6fa),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Expanded(
            flex: 2,
            child: Padding(
              padding: EdgeInsets.fromLTRB(30, 24, 22, 8),
              child: Align(alignment: Alignment.topLeft, child: Brand()),
            ),
          ),
          const Expanded(flex: 7, child: image),
          const Expanded(
            flex: 2,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 28, vertical: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '手中牵线，远端响应',
                        style: TextStyle(
                          color: ink,
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: .5,
                        ),
                      ),
                      SizedBox(height: 4),
                      Text(
                        '同账号设备一键直连 · 协助码临时求助',
                        style: TextStyle(color: muted, fontSize: 12.5),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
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
      message(context, '请先结束本次访问，再保存连接设置。', kind: NoticeKind.warning);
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
    title: const Row(
      children: [
        CircleAvatar(
          backgroundColor: selectedSurface,
          foregroundColor: primaryInk,
          child: Icon(Icons.dns_outlined, size: 20),
        ),
        SizedBox(width: 12),
        Expanded(child: Text('连接设置')),
      ],
    ),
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
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.next,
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
