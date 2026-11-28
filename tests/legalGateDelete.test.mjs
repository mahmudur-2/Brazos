import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

/**
 * P9-12 (Apple 5.1.1(v)) — a signed-in person stopped at the Terms (the revised-Terms gate, the
 * gate inside Setup, or the Terms check that did not load) can start the EXISTING account deletion
 * without accepting, and can sign out. Each screen below runs as written (its JSX compiled by
 * typescript) with its imports stubbed by name.
 */
const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8').replace(/\r\n/g, '\n');
const ts = createRequire(import.meta.url)('typescript');
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function compile(source) {
  return ts
    .transpileModule(source, {
      compilerOptions: { jsx: ts.JsxEmit.React, target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.ESNext },
    })
    .outputText.replace(/^import [\s\S]*?;$/gm, '')
    .replace(/^export (function|const) /gm, '$1 ');
}

/** Runs a compiled module with `deps` as its imports; returns the named functions (undefined if absent). */
function load(source, deps, names) {
  const keys = Object.keys(deps);
  const out = names.map((n) => `${n}: typeof ${n} === 'undefined' ? undefined : ${n}`).join(', ');
  return new Function(...keys, `${compile(source)}\nreturn { ${out} };`)(...keys.map((k) => deps[k]));
}

const React = {
  createElement: (type, props, ...children) => ({
    type,
    props: { ...(props ?? {}), children: children.length <= 1 ? children[0] : children },
  }),
  Fragment: 'Fragment',
};
const anyKey = new Proxy({}, { get: (_, key) => (key === Symbol.toPrimitive ? () => 0 : String(key)) });
const all = (node, out = []) => {
  if (Array.isArray(node)) node.forEach((n) => all(n, out));
  else if (node && typeof node === 'object' && 'type' in node) {
    out.push(node);
    all(node.props.children, out);
  }
  return out;
};
const textOf = (node) =>
  typeof node === 'string' ? node : Array.isArray(node) ? node.map(textOf).join('') : node?.props ? textOf(node.props.children) : '';

/** The plain hooks, one render. */
function hooks(effects = []) {
  return {
    useState: (init) => [typeof init === 'function' ? init() : init, () => {}],
    useRef: (init) => ({ current: init }),
    useEffect: (run) => effects.push(run),
    useCallback: (fn) => fn,
  };
}
const NavStack = { Navigator: 'Navigator', Screen: 'Screen' };
function DeleteAccountScreen() {}
function LegalGateScreen() {}

function legalGateModule(log) {
  class Value {
    interpolate() {
      return 0;
    }
    setValue() {}
  }
  return load(
    read('screens/LegalGateScreen.tsx'),
    {
      React,
      ...hooks(),
      AccessibilityInfo: { announceForAccessibility: () => {} },
      Animated: { Value, View: 'Animated.View', timing: () => ({ start: () => {} }) },
      Pressable: 'Pressable', ScrollView: 'ScrollView', Text: 'Text', View: 'View',
      StyleSheet: { create: (x) => x, hairlineWidth: 1 },
      useWindowDimensions: () => ({ width: 390, height: 844 }),
      SelectMark: 'SelectMark', SafeAreaView: 'SafeAreaView', Ionicons: 'Ionicons', AuthButton: 'AuthButton',
      MarkdownText: 'MarkdownText', Announce: 'Announce', Button: 'Button',
      useSafeAreaInsets: () => ({ top: 0, bottom: 34, left: 0, right: 0 }),
      useAuth: () => ({ logout: async () => (log.push('logout'), { error: null }) }),
      useReducedMotion: () => false,
      useNavigation: () => ({ navigate: (to) => log.push(`navigate ${to}`) }),
      createNativeStackNavigator: () => NavStack,
      confirmAsync: async (o) => (log.push(`confirm ${o.title} / ${o.confirmText}`), true),
      alertAsync: async (title) => log.push(`alert ${title}`),
      userMessage: (e) => e.message,
      acceptCurrentDocuments: async () => ({ error: null }),
      LEGAL_DOCUMENTS: { terms: { title: 'Terms of Service', body: '', version: '1' }, privacy: { title: 'Privacy Policy', body: '', version: '1' } },
      REQUIRED_DOCUMENTS: [{ key: 'terms', title: 'Terms of Service' }, { key: 'privacy', title: 'Privacy Policy' }],
      authRadius: anyKey, authShadows: anyKey, authSizes: anyKey, authSpacing: anyKey, authType: anyKey,
      spacing: anyKey, USE_NATIVE_DRIVER: true,
      litCardStyle: () => ({}), screenGround: () => ({}),
      themedStyles: (factory) => (colors) => factory(colors),
      useThemeColors: () => ({ palette: anyKey, isDark: false }),
      DeleteAccountScreen,
    },
    ['LegalGateScreen', 'LegalGateFlow', 'LegalGateExits'],
  );
}

test('P9-12: the Terms gate offers "Delete Account", which opens the existing delete screen, and "Sign Out"', async () => {
  const log = [];
  const { LegalGateScreen: Gate } = legalGateModule(log);
  const pressables = all(Gate({ onAccepted: () => {} })).filter((e) => e.type === 'Pressable' && e.props.accessibilityRole === 'button');
  const labels = pressables.map((p) => textOf(p.props.children));
  assert.ok(labels.includes('Delete Account'), `buttons: ${labels.join(', ')}`);
  assert.ok(labels.includes('Sign Out'), `buttons: ${labels.join(', ')}`);
  pressables.find((p) => textOf(p.props.children) === 'Delete Account').props.onPress();
  assert.deepEqual(log, ['navigate DeleteAccount']);
  await pressables.find((p) => textOf(p.props.children) === 'Sign Out').props.onPress();
  await tick();
  assert.deepEqual(log.slice(1), ['confirm Sign out? / Sign Out', 'logout']);
});

test('P9-12: the gate\'s own stack holds the gate first, then the existing delete screen in gate mode', () => {
  const { LegalGateFlow } = legalGateModule([]);
  assert.equal(typeof LegalGateFlow, 'function', 'LegalGateFlow is exported');
  const first = { type: 'first' };
  const screens = all(LegalGateFlow({ children: first })).filter((e) => e.type === 'Screen');
  assert.deepEqual(screens.map((s) => s.props.name), ['LegalGate', 'DeleteAccount']);
  assert.equal(screens[0].props.children(), first);
  const del = screens[1].props.children();
  assert.equal(del.type, DeleteAccountScreen);
  assert.equal(del.props.gate, true);
});

test('P9-12: the gate\'s exits under the failed Terms check: "Delete Account" opens the delete screen, "Sign Out" signs out', async () => {
  const log = [];
  const { LegalGateExits } = legalGateModule(log);
  assert.equal(typeof LegalGateExits, 'function', 'LegalGateExits is exported');
  const buttons = all(LegalGateExits()).filter((e) => e.type === 'Button');
  assert.deepEqual(buttons.map((b) => [b.props.title, b.props.variant]), [['Delete Account', 'quiet'], ['Sign Out', 'quiet']]);
  buttons[0].props.onPress();
  buttons[1].props.onPress();
  await tick();
  assert.deepEqual(log, ['navigate DeleteAccount', 'logout']);
});

test('P9-12: Setup\'s stack registers the existing delete screen in gate mode (its gate is reached from Setup)', () => {
  const { OnboardingFlow } = load(
    read('screens/OnboardingFlow.tsx'),
    {
      React, createNativeStackNavigator: () => NavStack, useNavigation: () => ({}), authColors: anyKey,
      LegalGateScreen, SetupScreen: function SetupScreen() {}, DeleteAccountScreen,
    },
    ['OnboardingFlow'],
  );
  const screens = all(OnboardingFlow({ legalComplete: false, onLegalAccepted: () => {}, onFinished: () => {} })).filter((e) => e.type === 'Screen');
  const del = screens.find((s) => s.props.name === 'DeleteAccount');
  assert.ok(del, `screens: ${screens.map((s) => s.props.name).join(', ')}`);
  const el = del.props.children();
  assert.equal(el.type, DeleteAccountScreen);
  assert.equal(el.props.gate, true);
});

/** App.tsx's RootNavigator, run as written, signed in and set up, with the legal answer given. */
function rootNavigator(legal) {
  const app = read('App.tsx');
  const source = app.slice(app.indexOf('function RootNavigator() {'), app.indexOf('function QueryAuthBridge() {'));
  const stubs = {};
  for (const name of ['LegalGateFlow', 'LegalGateExits', 'ScreenStateView', 'OnboardingFlow', 'MainTabs', 'AuthFlow', 'ResetPasswordScreen', 'UpdateStopScreen']) {
    stubs[name] = { [name]: function () {} }[name];
  }
  const { RootNavigator } = load(
    source,
    {
      React, ...hooks(), ...stubs, LegalGateScreen, View: 'View', ActivityIndicator: 'ActivityIndicator',
      useAuth: () => ({ user: { id: 'u1' }, loading: false, suspended: false }),
      useThemeColors: () => ({ palette: anyKey }),
      useLegalGate: () => legal,
      useSetupStatus: () => ({ state: 'complete' }),
      useOnline: () => true,
      useUpdateStop: () => false,
      usePushNotifications: () => {},
      useNotificationModeBridge: () => ({}),
      isRecoveryPending: () => false,
      subscribeRecovery: () => () => {},
      useReportLaunchReady: () => () => {},
      styles: { loader: {} },
    },
    ['RootNavigator'],
  );
  return { tree: RootNavigator(), stubs };
}

test('P9-12: App.tsx puts the revised-Terms gate and the failed Terms check in the gate\'s stack, with a way out', () => {
  const legal = { state: 'needs_acceptance', markAccepted: () => {}, recheck: () => {} };
  let { tree, stubs } = rootNavigator(legal);
  assert.equal(tree.type, stubs.LegalGateFlow, 'the revised-Terms gate');
  assert.equal(tree.props.children.type, LegalGateScreen);
  assert.equal(tree.props.children.props.onAccepted, legal.markAccepted);

  legal.state = 'unknown';
  ({ tree, stubs } = rootNavigator(legal));
  assert.equal(tree.type, stubs.LegalGateFlow, 'the failed Terms check');
  const inside = all(tree.props.children);
  const state = inside.find((e) => e.type === stubs.ScreenStateView);
  assert.equal(state.props.state.onRetry, legal.recheck, 'the retry stays');
  assert.ok(inside.some((e) => e.type === stubs.LegalGateExits), 'Delete Account and Sign Out under it');
});

function deleteScreen(suspended) {
  const effects = [];
  const routable = [];
  const { DeleteAccountScreen: Screen } = load(
    read('screens/DeleteAccountScreen.tsx'),
    {
      React, ...hooks(effects), Pressable: 'Pressable', Text: 'Text', View: 'View', Ionicons: 'Ionicons',
      StyleSheet: { create: (x) => x }, TextField: 'TextField', FormScreen: 'FormScreen', Button: 'Button', Card: 'Card',
      useNavigation: () => ({}), useAuth: () => ({ user: { id: 'u1' }, suspended }),
      fetchAccountDeletionBlockers: async () => ({ data: [], error: null }),
      formatBlockerList: (_data, opts) => (routable.push(opts.routable), { rows: [], headline: '' }),
      userMessage: (e) => e.message, CONTACT_SUPPORT_LINE: '', SUPPORT_EMAIL: '', paymentsMode: 'disabled',
      goBackOrHome: () => {}, navigateAcrossTabs: () => {}, fetchJobById: async () => ({}), alertAsync: async () => {},
      confirmAsync: async () => false, signOutLocally: async () => true, SIGN_OUT_UNFINISHED_MESSAGE: '',
      deleteMyAccount: async () => ({}), cardSweepMessage: () => '', removeEverySavedCard: async () => ({}),
      openSupportMail: async () => {},
      EYEBROW_TYPE: anyKey, spacing: anyKey, textScale: anyKey,
      themedStyles: (factory) => (colors) => factory(colors),
      useThemeColors: () => ({ palette: anyKey }),
    },
    ['DeleteAccountScreen'],
  );
  return { Screen, effects, routable };
}

test('P9-12: opened from a Terms gate, the existing delete screen sits outside the tabs and opens no other screen', async () => {
  const gated = deleteScreen(false);
  const tree = gated.Screen({ gate: true });
  assert.equal(tree.type, 'FormScreen');
  assert.equal(tree.props.insideTabs, false);
  gated.effects.forEach((run) => run());
  await tick();
  assert.deepEqual(gated.routable, [false], 'blocker rows name support instead of opening a job');

  // Unchanged from Account & Safety: inside the tabs, rows open their screens.
  const normal = deleteScreen(false);
  assert.equal(normal.Screen({}).props.insideTabs, true);
  normal.effects.forEach((run) => run());
  await tick();
  assert.deepEqual(normal.routable, [true]);
});

test('(b) Setup\'s way out is "Sign Out", in Title Case', () => {
  const setup = read('screens/SetupScreen.tsx');
  assert.ok(setup.includes('<Text style={styles.signOut}>Sign Out</Text>'), 'the label reads "Sign Out"');
  assert.ok(!setup.includes('>Sign out<'), 'no "Sign out" label is left');
});
