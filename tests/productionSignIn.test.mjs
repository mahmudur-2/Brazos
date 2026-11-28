import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

/**
 * B12 (the part still open) — production signs in by phone only (email sign-in is off on the
 * production server), so a production build shows no email route. The switch is the build's own
 * variant (config/env.ts isProduction); preview keeps the route (.maestro/01-auth.yml taps it).
 */
const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8').replace(/\r\n/g, '\n');
const ts = createRequire(import.meta.url)('typescript');

const anyKey = new Proxy({}, { get: (_, key) => String(key) });
const all = (node, out = []) => {
  if (Array.isArray(node)) node.forEach((n) => all(n, out));
  else if (node && typeof node === 'object' && 'type' in node) {
    out.push(node);
    all(node.props.children, out);
    for (const value of Object.values(node.props)) if (value && typeof value === 'object' && 'type' in value) all(value, out);
  }
  return out;
};

/** SignInScreen run as written, its imports stubbed by name, for one build. */
function signIn(isProduction) {
  const js = ts
    .transpileModule(read('screens/SignInScreen.tsx'), {
      compilerOptions: { jsx: ts.JsxEmit.React, target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.ESNext },
    })
    .outputText.replace(/^import [\s\S]*?;$/gm, '')
    .replace(/^export function /gm, 'function ');
  const deps = {
    React: {
      createElement: (type, props, ...children) => ({ type, props: { ...(props ?? {}), children: children.length <= 1 ? children[0] : children } }),
      Fragment: 'Fragment',
    },
    useState: (init) => [init, () => {}],
    useRef: (init) => ({ current: init }),
    useEffect: () => {},
    StyleSheet: { create: (x) => x }, Text: 'Text', View: 'View',
    useNavigation: () => ({ navigate: () => {}, goBack: () => {} }),
    AuthButton: 'AuthButton', AuthNotice: 'AuthNotice', AuthScaffold: 'AuthScaffold', Card: 'Card', PhoneNumberInput: 'PhoneNumberInput',
    authSizes: { button: 52 }, authSpacing: { md: 12, xl: 32, sm: 8, xxl: 40, lg: 16 }, authType: anyKey,
    authSurface: () => ({ accent: 'accent' }), fonts: anyKey,
    themedStyles: (factory) => (colors) => factory(colors),
    useThemeColors: () => ({ palette: anyKey, isDark: false }),
    DEFAULT_COUNTRY: {}, maskE164: () => '', phoneValidationError: () => null, toE164: () => null,
    phoneAuth: {},
    isProduction,
  };
  const names = Object.keys(deps);
  const { SignInScreen } = new Function(...names, `${js}\nreturn { SignInScreen };`)(...names.map((n) => deps[n]));
  const tree = SignInScreen();
  return { tree, buttons: all(tree).filter((e) => e.type === 'AuthButton').map((b) => b.props.title) };
}

test('B12: a production build\'s Sign In offers no email route, and Continue sits on the keyboard', () => {
  const production = signIn(true);
  assert.deepEqual(production.buttons, ['Continue']);
  assert.equal(production.tree.props.footerBelowLead, 0, 'nothing stacks under Continue');
  // Development and preview keep it.
  const preview = signIn(false);
  assert.deepEqual(preview.buttons, ['Continue', 'Use Email Instead']);
  assert.equal(preview.tree.props.footerBelowLead, 12 + 52);
  assert.match(read('screens/SignInScreen.tsx'), /import \{ isProduction \} from '\.\.\/config\/env';/);
});

test('B12 (2b): no phone sign-in message points at email', async () => {
  const { PHONE_AUTH_MESSAGES } = await import(pathToFileURL(join(root, 'lib/phoneAuth/errors.ts')).href);
  const pointing = Object.entries(PHONE_AUTH_MESSAGES).filter(([, text]) => /email/i.test(text));
  assert.deepEqual(pointing, []);
  assert.equal(PHONE_AUTH_MESSAGES['sms-not-configured'], "We couldn't send a text message right now. Try again in a moment.");
  assert.equal(PHONE_AUTH_MESSAGES['unknown-account'], "We couldn't send a code to that number. Check it, or create an account.");
  assert.equal(PHONE_AUTH_MESSAGES['identity-conflict'], 'That number is already connected to an account. Sign in with it instead.');
  assert.equal(PHONE_AUTH_MESSAGES.unknown, 'Something went wrong. Try again.');
});
