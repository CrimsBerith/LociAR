/**
 * Branded account emails (password reset, email verification), sent by sendAccountEmail through Resend.
 * Pure: builds the locidrop.com/account link and the message in the app's 12 languages (unit-tested).
 */
import { bumpWindow, type WindowState } from './limits';

export type AccountEmailKind = 'password_reset' | 'verify_email';

export const ACCOUNT_PAGE = 'https://locidrop.com/account/';
const LOGO = 'https://locidrop.com/assets/locidrop-icon-512.png';
export const EMAIL_LANGUAGES = ['tr', 'en', 'de', 'es', 'fr', 'pt', 'ru', 'ar', 'hi', 'bn', 'ja', 'zh-Hans'] as const;
export type EmailLanguage = typeof EMAIL_LANGUAGES[number];

type Copy = { subject: string; heading: string; body: string; button: string; fallback: string; ignore: string };
type Strings = { reset: Copy; verify: Copy; footer: string };

const S: Record<EmailLanguage, Strings> = {
  tr: {
    reset: { subject: 'LociDrop şifreni sıfırla', heading: 'Yeni bir şifre belirle', body: 'LociDrop hesabın için şifre sıfırlama isteği aldık. Yeni şifreni belirlemek için aşağıdaki düğmeye dokun. Bağlantı 1 saat geçerlidir.', button: 'Yeni şifre belirle', fallback: 'Düğme çalışmazsa bu bağlantıyı tarayıcında aç:', ignore: 'Bu isteği sen yapmadıysan bu e-postayı yok sayabilirsin; şifren değişmez.' },
    verify: { subject: 'LociDrop e-posta adresini doğrula', heading: 'E-posta adresini doğrula', body: 'LociDrop\'a hoş geldin! Hesabını kullanmaya başlamak için e-posta adresini doğrula.', button: 'E-postamı doğrula', fallback: 'Düğme çalışmazsa bu bağlantıyı tarayıcında aç:', ignore: 'Bu hesabı sen açmadıysan bu e-postayı yok sayabilirsin.' },
    footer: 'LociDrop · Notlarını gerçek dünyada bırak. Sorun mu var? support@locidrop.com',
  },
  en: {
    reset: { subject: 'Reset your LociDrop password', heading: 'Choose a new password', body: 'We got a request to reset the password for your LociDrop account. Tap the button below to choose a new one. The link works for 1 hour.', button: 'Choose a new password', fallback: 'If the button doesn\'t work, open this link in your browser:', ignore: 'If you didn\'t ask for this, you can ignore this email; your password won\'t change.' },
    verify: { subject: 'Verify your email for LociDrop', heading: 'Verify your email', body: 'Welcome to LociDrop! Verify your email address to start using your account.', button: 'Verify my email', fallback: 'If the button doesn\'t work, open this link in your browser:', ignore: 'If you didn\'t create this account, you can ignore this email.' },
    footer: 'LociDrop · Leave notes in the real world. Need help? support@locidrop.com',
  },
  de: {
    reset: { subject: 'LociDrop-Passwort zurücksetzen', heading: 'Neues Passwort festlegen', body: 'Wir haben eine Anfrage erhalten, das Passwort deines LociDrop-Kontos zurückzusetzen. Tippe auf die Schaltfläche, um ein neues festzulegen. Der Link gilt 1 Stunde.', button: 'Neues Passwort festlegen', fallback: 'Wenn die Schaltfläche nicht funktioniert, öffne diesen Link im Browser:', ignore: 'Wenn du das nicht angefordert hast, ignoriere diese E-Mail; dein Passwort bleibt gleich.' },
    verify: { subject: 'Bestätige deine E-Mail für LociDrop', heading: 'E-Mail-Adresse bestätigen', body: 'Willkommen bei LociDrop! Bestätige deine E-Mail-Adresse, um dein Konto zu nutzen.', button: 'E-Mail bestätigen', fallback: 'Wenn die Schaltfläche nicht funktioniert, öffne diesen Link im Browser:', ignore: 'Wenn du dieses Konto nicht erstellt hast, ignoriere diese E-Mail.' },
    footer: 'LociDrop · Notizen in der echten Welt hinterlassen. Hilfe? support@locidrop.com',
  },
  es: {
    reset: { subject: 'Restablece tu contraseña de LociDrop', heading: 'Elige una contraseña nueva', body: 'Recibimos una solicitud para restablecer la contraseña de tu cuenta de LociDrop. Toca el botón para elegir una nueva. El enlace funciona durante 1 hora.', button: 'Elegir contraseña nueva', fallback: 'Si el botón no funciona, abre este enlace en tu navegador:', ignore: 'Si no lo solicitaste, ignora este correo; tu contraseña no cambiará.' },
    verify: { subject: 'Verifica tu correo para LociDrop', heading: 'Verifica tu correo', body: '¡Te damos la bienvenida a LociDrop! Verifica tu dirección de correo para empezar a usar tu cuenta.', button: 'Verificar mi correo', fallback: 'Si el botón no funciona, abre este enlace en tu navegador:', ignore: 'Si no creaste esta cuenta, ignora este correo.' },
    footer: 'LociDrop · Deja notas en el mundo real. ¿Necesitas ayuda? support@locidrop.com',
  },
  fr: {
    reset: { subject: 'Réinitialise ton mot de passe LociDrop', heading: 'Choisis un nouveau mot de passe', body: 'Nous avons reçu une demande de réinitialisation du mot de passe de ton compte LociDrop. Touche le bouton pour en choisir un nouveau. Le lien est valable 1 heure.', button: 'Choisir un mot de passe', fallback: 'Si le bouton ne fonctionne pas, ouvre ce lien dans ton navigateur :', ignore: 'Si tu n\'as rien demandé, ignore cet e-mail ; ton mot de passe ne changera pas.' },
    verify: { subject: 'Vérifie ton e-mail pour LociDrop', heading: 'Vérifie ton adresse e-mail', body: 'Bienvenue sur LociDrop ! Vérifie ton adresse e-mail pour commencer à utiliser ton compte.', button: 'Vérifier mon e-mail', fallback: 'Si le bouton ne fonctionne pas, ouvre ce lien dans ton navigateur :', ignore: 'Si tu n\'as pas créé ce compte, ignore cet e-mail.' },
    footer: 'LociDrop · Laisse des notes dans le monde réel. Besoin d\'aide ? support@locidrop.com',
  },
  pt: {
    reset: { subject: 'Redefina sua senha do LociDrop', heading: 'Escolha uma nova senha', body: 'Recebemos um pedido para redefinir a senha da sua conta LociDrop. Toque no botão para escolher uma nova. O link vale por 1 hora.', button: 'Escolher nova senha', fallback: 'Se o botão não funcionar, abra este link no navegador:', ignore: 'Se você não pediu isso, ignore este e-mail; sua senha não vai mudar.' },
    verify: { subject: 'Verifique seu e-mail no LociDrop', heading: 'Verifique seu e-mail', body: 'Boas-vindas ao LociDrop! Verifique seu endereço de e-mail para começar a usar sua conta.', button: 'Verificar meu e-mail', fallback: 'Se o botão não funcionar, abra este link no navegador:', ignore: 'Se você não criou esta conta, ignore este e-mail.' },
    footer: 'LociDrop · Deixe notas no mundo real. Precisa de ajuda? support@locidrop.com',
  },
  ru: {
    reset: { subject: 'Сброс пароля LociDrop', heading: 'Придумай новый пароль', body: 'Мы получили запрос на сброс пароля аккаунта LociDrop. Нажми кнопку ниже, чтобы задать новый. Ссылка действует 1 час.', button: 'Задать новый пароль', fallback: 'Если кнопка не работает, открой эту ссылку в браузере:', ignore: 'Если ты этого не запрашивал, просто проигнорируй письмо — пароль не изменится.' },
    verify: { subject: 'Подтверди почту для LociDrop', heading: 'Подтверди адрес почты', body: 'Добро пожаловать в LociDrop! Подтверди адрес почты, чтобы начать пользоваться аккаунтом.', button: 'Подтвердить почту', fallback: 'Если кнопка не работает, открой эту ссылку в браузере:', ignore: 'Если ты не создавал этот аккаунт, проигнорируй письмо.' },
    footer: 'LociDrop · Оставляй заметки в реальном мире. Нужна помощь? support@locidrop.com',
  },
  ar: {
    reset: { subject: 'إعادة تعيين كلمة مرور LociDrop', heading: 'اختر كلمة مرور جديدة', body: 'تلقّينا طلبًا لإعادة تعيين كلمة مرور حسابك في LociDrop. اضغط على الزر أدناه لاختيار كلمة جديدة. الرابط صالح لمدة ساعة واحدة.', button: 'اختيار كلمة مرور جديدة', fallback: 'إذا لم يعمل الزر، افتح هذا الرابط في المتصفح:', ignore: 'إذا لم تطلب ذلك، تجاهل هذه الرسالة؛ لن تتغير كلمة المرور.' },
    verify: { subject: 'تحقّق من بريدك في LociDrop', heading: 'تحقّق من بريدك الإلكتروني', body: 'مرحبًا بك في LociDrop! تحقّق من بريدك الإلكتروني لتبدأ استخدام حسابك.', button: 'التحقق من بريدي', fallback: 'إذا لم يعمل الزر، افتح هذا الرابط في المتصفح:', ignore: 'إذا لم تنشئ هذا الحساب، تجاهل هذه الرسالة.' },
    footer: 'LociDrop · اترك ملاحظاتك في العالم الحقيقي. تحتاج إلى مساعدة؟ support@locidrop.com',
  },
  hi: {
    reset: { subject: 'अपना LociDrop पासवर्ड रीसेट करें', heading: 'नया पासवर्ड चुनें', body: 'हमें आपके LociDrop खाते का पासवर्ड रीसेट करने का अनुरोध मिला है। नया पासवर्ड चुनने के लिए नीचे दिया बटन दबाएँ। लिंक 1 घंटे तक काम करेगा।', button: 'नया पासवर्ड चुनें', fallback: 'अगर बटन काम न करे, तो यह लिंक ब्राउज़र में खोलें:', ignore: 'अगर आपने यह अनुरोध नहीं किया, तो इस ईमेल को अनदेखा करें; आपका पासवर्ड नहीं बदलेगा।' },
    verify: { subject: 'LociDrop के लिए अपना ईमेल सत्यापित करें', heading: 'अपना ईमेल सत्यापित करें', body: 'LociDrop में आपका स्वागत है! खाता इस्तेमाल शुरू करने के लिए अपना ईमेल पता सत्यापित करें।', button: 'मेरा ईमेल सत्यापित करें', fallback: 'अगर बटन काम न करे, तो यह लिंक ब्राउज़र में खोलें:', ignore: 'अगर यह खाता आपने नहीं बनाया, तो इस ईमेल को अनदेखा करें।' },
    footer: 'LociDrop · असली दुनिया में नोट छोड़ें। मदद चाहिए? support@locidrop.com',
  },
  bn: {
    reset: { subject: 'আপনার LociDrop পাসওয়ার্ড রিসেট করুন', heading: 'নতুন পাসওয়ার্ড বেছে নিন', body: 'আপনার LociDrop অ্যাকাউন্টের পাসওয়ার্ড রিসেটের অনুরোধ পেয়েছি। নতুন পাসওয়ার্ড বেছে নিতে নিচের বোতামে চাপুন। লিংকটি ১ ঘণ্টা কাজ করবে।', button: 'নতুন পাসওয়ার্ড বেছে নিন', fallback: 'বোতাম কাজ না করলে এই লিংকটি ব্রাউজারে খুলুন:', ignore: 'আপনি এটি না চাইলে এই ইমেল উপেক্ষা করুন; আপনার পাসওয়ার্ড বদলাবে না।' },
    verify: { subject: 'LociDrop-এর জন্য আপনার ইমেল যাচাই করুন', heading: 'আপনার ইমেল যাচাই করুন', body: 'LociDrop-এ স্বাগতম! অ্যাকাউন্ট ব্যবহার শুরু করতে আপনার ইমেল ঠিকানা যাচাই করুন।', button: 'আমার ইমেল যাচাই করুন', fallback: 'বোতাম কাজ না করলে এই লিংকটি ব্রাউজারে খুলুন:', ignore: 'এই অ্যাকাউন্ট আপনি না খুলে থাকলে এই ইমেল উপেক্ষা করুন।' },
    footer: 'LociDrop · বাস্তব জগতে নোট রেখে যান। সাহায্য লাগবে? support@locidrop.com',
  },
  ja: {
    reset: { subject: 'LociDropのパスワード再設定', heading: '新しいパスワードを設定', body: 'LociDropアカウントのパスワード再設定のリクエストを受け付けました。下のボタンから新しいパスワードを設定してください。リンクの有効期限は1時間です。', button: '新しいパスワードを設定', fallback: 'ボタンが動かない場合は、このリンクをブラウザで開いてください：', ignore: '心当たりがない場合は、このメールを無視してください。パスワードは変わりません。' },
    verify: { subject: 'LociDropのメールアドレス確認', heading: 'メールアドレスを確認', body: 'LociDropへようこそ！アカウントを使い始めるには、メールアドレスを確認してください。', button: 'メールアドレスを確認', fallback: 'ボタンが動かない場合は、このリンクをブラウザで開いてください：', ignore: 'このアカウントを作成していない場合は、このメールを無視してください。' },
    footer: 'LociDrop · 現実の場所にノートを残そう。お困りですか？ support@locidrop.com',
  },
  'zh-Hans': {
    reset: { subject: '重置你的 LociDrop 密码', heading: '设置新密码', body: '我们收到了重置你的 LociDrop 账户密码的请求。点按下方按钮设置新密码。链接 1 小时内有效。', button: '设置新密码', fallback: '如果按钮无法使用，请在浏览器中打开此链接：', ignore: '如果不是你本人申请，请忽略此邮件，你的密码不会改变。' },
    verify: { subject: '验证你的 LociDrop 邮箱', heading: '验证你的邮箱', body: '欢迎使用 LociDrop！请验证你的邮箱地址，开始使用你的账户。', button: '验证我的邮箱', fallback: '如果按钮无法使用，请在浏览器中打开此链接：', ignore: '如果你没有创建此账户，请忽略此邮件。' },
    footer: 'LociDrop · 在真实世界留下笔记。需要帮助？support@locidrop.com',
  },
};

export function emailLanguage(value: unknown): EmailLanguage {
  if (typeof value !== 'string') return 'en';
  const tag = value.trim().toLowerCase();
  if (tag.startsWith('zh')) return 'zh-Hans';
  const base = tag.split(/[-_]/)[0];
  return (EMAIL_LANGUAGES as readonly string[]).includes(base) ? base as EmailLanguage : 'en';
}

/**
 * Turns a Firebase Admin action link into the locidrop.com/account link with the same one-time code.
 * Only `mode` and `oobCode` are carried over: the link's own apiKey belongs to the iOS app.
 */
export function accountLink(firebaseLink: string, language: EmailLanguage): string {
  const source = new URL(firebaseLink);
  const mode = source.searchParams.get('mode');
  const code = source.searchParams.get('oobCode');
  if (!mode || !code || !/^(resetPassword|verifyEmail)$/.test(mode)) throw new Error('unexpected_action_link');
  const target = new URL(ACCOUNT_PAGE);
  target.searchParams.set('mode', mode);
  target.searchParams.set('oobCode', code);
  target.searchParams.set('lang', language);
  return target.toString();
}

const escapeHtml = (value: string) => value.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', '\'': '&#39;' }[c]!));

export function accountEmail(kind: AccountEmailKind, language: EmailLanguage, link: string): { subject: string; html: string; text: string } {
  const strings = S[language];
  const copy = kind === 'password_reset' ? strings.reset : strings.verify;
  const dir = language === 'ar' ? 'rtl' : 'ltr';
  const align = dir === 'rtl' ? 'right' : 'left';
  const h = escapeHtml;
  const font = '-apple-system,BlinkMacSystemFont,\'Segoe UI\',Roboto,Helvetica,Arial,sans-serif';
  const html = `<!doctype html>
<html lang="${language}" dir="${dir}">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="dark light"><meta name="supported-color-schemes" content="dark light"><title>${h(copy.subject)}</title></head>
<body style="margin:0;padding:0;background:#12171C;">
<div style="display:none;max-height:0;overflow:hidden;opacity:0;">${h(copy.body)}</div>
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" bgcolor="#12171C" style="background:#12171C;">
<tr><td align="center" style="padding:40px 16px;">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" style="max-width:520px;">
<tr><td align="center" style="padding:0 0 24px;"><img src="${LOGO}" width="64" height="64" alt="LociDrop" style="display:block;width:64px;height:64px;border-radius:16px;border:0;"></td></tr>
<tr><td bgcolor="#1C252A" style="background:#1C252A;border:1px solid #2C363D;border-radius:24px;padding:36px 32px;" dir="${dir}">
<h1 style="margin:0 0 14px;font:700 24px/1.25 ${font};color:#F2EFE8;text-align:${align};">${h(copy.heading)}</h1>
<p style="margin:0 0 28px;font:400 16px/1.6 ${font};color:#B4BCC0;text-align:${align};">${h(copy.body)}</p>
<table role="presentation" cellspacing="0" cellpadding="0" border="0" width="100%"><tr><td align="center" bgcolor="#F2EFE8" style="border-radius:14px;">
<a href="${h(link)}" style="display:block;padding:16px 24px;font:600 16px/1.2 ${font};color:#1A2127;text-decoration:none;border-radius:14px;">${h(copy.button)}</a>
</td></tr></table>
<p style="margin:28px 0 6px;font:400 13px/1.5 ${font};color:#98A2A9;text-align:${align};">${h(copy.fallback)}</p>
<p style="margin:0 0 24px;font:400 12px/1.5 ${font};word-break:break-all;text-align:${align};"><a href="${h(link)}" style="color:#96B6E0;">${h(link)}</a></p>
<p style="margin:0;padding-top:20px;border-top:1px solid #2C363D;font:400 13px/1.5 ${font};color:#98A2A9;text-align:${align};">${h(copy.ignore)}</p>
</td></tr>
<tr><td align="center" style="padding:24px 8px 0;font:400 12px/1.5 ${font};color:#6F7A81;">${h(strings.footer)}</td></tr>
</table>
</td></tr>
</table>
</body>
</html>`;
  const text = `${copy.heading}\n\n${copy.body}\n\n${link}\n\n${copy.ignore}\n\n— ${strings.footer}\n`;
  return { subject: copy.subject, html, text };
}

export const ACCOUNT_EMAIL_LIMITS = {
  address: [{ windowMs: 3_600_000, max: 3 }, { windowMs: 86_400_000, max: 8 }],
  ip: [{ windowMs: 3_600_000, max: 20 }],
} as const;

export type EmailQuota = Record<string, Partial<WindowState> | undefined>;

/** Every window must allow the email; a refused request counts nowhere. */
export function nextEmailQuota(state: EmailQuota | undefined, limits: readonly { windowMs: number; max: number }[], nowMs: number) {
  const steps = limits.map(limit => bumpWindow(state?.[`w${limit.windowMs}`], nowMs, limit.windowMs, limit.max));
  if (steps.some(step => !step.allowed)) return { allowed: false as const, next: null };
  return { allowed: true as const, next: Object.fromEntries(steps.map((step, i) => [`w${limits[i].windowMs}`, step.next])) };
}

export function normalizeEmail(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const email = value.trim().toLowerCase();
  return email.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? email : null;
}

