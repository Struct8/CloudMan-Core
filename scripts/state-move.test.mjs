// What state-move.mjs answers, for the move between two states
// (`move_to_state` in pipeline.sh). Needs only node.
//
// Usage:
//   node scripts/state-move.test.mjs

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCRIPT = path.join(HERE, 'state-move.mjs');

let failures = 0;
function check(label, expected, got) {
	const ok = JSON.stringify(expected) === JSON.stringify(got);
	console.log(`${ok ? 'PASS' : 'FAIL'} - ${label}`);
	if (!ok) {
		console.log(`         expected: ${JSON.stringify(expected)}`);
		console.log(`         got:      ${JSON.stringify(got)}`);
		failures++;
	}
}

function run(args, input = '') {
	const r = spawnSync(process.execPath, [SCRIPT, ...args], { input, encoding: 'utf-8' });
	return { status: r.status, out: r.stdout, err: r.stderr };
}

const spec = (value) => run(['spec', JSON.stringify(value)]);

// ---------------------------------------------------------------- spec
let r = spec({
	path: 'acct/Network',
	moves: [
		{ from: 'aws_s3_bucket.logs', to: 'aws_s3_bucket.logs' },
		{ from: 'module.net.aws_vpc.main', to: 'module.net.aws_vpc.main' },
		{ from: 'aws_instance.web["a"]', to: 'aws_instance.web_2["a"]' }
	]
});
check('a valid move prints the folder, then one tab-separated pair per line', [0, [
	'acct/Network',
	'aws_s3_bucket.logs\taws_s3_bucket.logs',
	'module.net.aws_vpc.main\tmodule.net.aws_vpc.main',
	'aws_instance.web["a"]\taws_instance.web_2["a"]'
]], [r.status, r.out.trimEnd().split('\n')]);

r = spec({ path: './acct/Network/', moves: [{ from: 'a.b', to: 'a.b' }] });
check('a leading ./ and a trailing / are dropped from the folder', 'acct/Network', r.out.split('\n')[0]);

for (const [label, value] of [
	['no folder', { moves: [{ from: 'a.b', to: 'a.b' }] }],
	['an absolute folder', { path: '/etc', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['a folder that climbs out', { path: 'acct/../../x', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['a Windows folder', { path: 'C:\\x', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['the root itself', { path: '.', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['no moves', { path: 'x', moves: [] }],
	['an address shaped like a flag', { path: 'x', moves: [{ from: '-state=/tmp/s', to: 'a.b' }] }],
	['an address with a space', { path: 'x', moves: [{ from: 'a.b c', to: 'a.b' }] }],
	['an address with a tab', { path: 'x', moves: [{ from: 'a.b', to: 'a.\tb' }] }],
	// jq -c writes a NUL as `\u0000`, node reads it back, and bash drops it
	// from what `$(...)` reads: `.\0./` would reach the engine as `../`.
	['a folder that climbs out through NUL bytes', { path: '.\u0000./.\u0000./x', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['an address that is a flag after a NUL byte', { path: 'x', moves: [{ from: '\u0000-state=/tmp/s', to: 'a.b' }] }],
	['an address with another control character', { path: 'x', moves: [{ from: 'a.b\u007f', to: 'a.b' }] }],
	['the same source twice', { path: 'x', moves: [{ from: 'a.b', to: 'a.c' }, { from: 'a.b', to: 'a.d' }] }],
	['two sources to one address', { path: 'x', moves: [{ from: 'a.b', to: 'a.c' }, { from: 'a.d', to: 'a.c' }] }],
	['a list instead of an object', [{ from: 'a.b', to: 'a.b' }]]
]) {
	r = spec(value);
	check(`refused: ${label}`, [1, true, ''], [r.status, r.err.startsWith('Error: '), r.out]);
}
r = run(['spec', 'not json']);
check('refused: text that is not JSON', 1, r.status);

// ---------------------------------------------------------------- head
check('a state never written reads as empty', 'empty\n', run(['head'], '').out);
check('a state gives its serial and lineage', '7 abc-123\n', run(['head'], JSON.stringify({ version: 4, serial: 7, lineage: 'abc-123', resources: [] })).out);
check('something that is not a state is refused', 1, run(['head'], '{"x":1}').status);

// ---------------------------------------------------------------- reserial
const state = { version: 4, serial: 3, lineage: 'l', resources: [{ mode: 'managed', type: 't', name: 'n', instances: [{ attributes: { secret: 's' } }] }] };
r = run(['reserial', '12'], JSON.stringify(state));
const back = JSON.parse(r.out);
check('reserial changes the serial and nothing else', { ...state, serial: 12 }, back);
check('reserial refuses a serial that is not positive', 1, run(['reserial', '0'], JSON.stringify(state)).status);

// The file as Terraform writes it, with a number JSON.parse would round.
const big = '{\n  "version": 4,\n  "terraform_version": "1.5.7",\n  "serial": 3,\n  "lineage": "l",\n  "outputs": {},\n  "resources": [\n    {\n      "attributes": {\n        "serial": 3,\n        "size": 12345678901234567890\n      }\n    }\n  ]\n}\n';
r = run(['reserial', '4'], big);
check('reserial writes everything else byte for byte, numbers above 2^53 included',
	[0, big.replace('"serial": 3,\n  "lineage"', '"serial": 4,\n  "lineage"')], [r.status, r.out]);
const nestedFirst = '{"resources":[{"attributes":{"serial":3}}],"version":4,"serial":3,"lineage":"l"}';
r = run(['reserial', '4'], nestedFirst);
check('reserial refuses a state whose first "serial" is not its own', [1, ''], [r.status, r.out]);
check('reserial refuses an empty state', 1, run(['reserial', '5'], '').status);

// ---------------------------------------------------------------- same
const sentFile = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'state-move-')), 'sent.tfstate');
fs.writeFileSync(sentFile, JSON.stringify({ ...state, serial: 4 }));
check('same: the state the push wrote, one serial later, is what was sent', 0,
	run(['same', sentFile], JSON.stringify({ ...state, serial: 5 })).status);
check('same: the state read before the push is not', 1,
	run(['same', sentFile], JSON.stringify({ ...state, resources: [] })).status);
check('same: another lineage is not', 1,
	run(['same', sentFile], JSON.stringify({ ...state, serial: 5, lineage: 'other' })).status);
check('same: a state never written is not', 1, run(['same', sentFile], '').status);
fs.rmSync(path.dirname(sentFile), { recursive: true, force: true });

// ---------------------------------------------------------------- pairs and lines
check('pairs', [{ from: 'a.b', to: 'a.c' }, { from: 'x.y["k"]', to: 'x.y["k"]' }],
	JSON.parse(run(['pairs'], 'a.b\ta.c\nx.y["k"]\tx.y["k"]\n').out));
check('pairs of nothing', [], JSON.parse(run(['pairs'], '').out));
check('lines', ['a.b', 'c.d'], JSON.parse(run(['lines'], 'a.b\n\nc.d\n').out));
check('an unknown command is refused', 1, run(['nope']).status);

// ---------------------------------------------------------------- backend
const odd = '/tmp/work "quoted"\\dir/source.check.tfstate';
r = run(['backend', odd]);
check('backend writes a local backend reading the file, whatever its path holds', [0, odd],
	[r.status, JSON.parse(r.out).terraform.backend.local.path]);
check('backend refuses a path with a control character', 1, run(['backend', '/tmp/a\nb']).status);
check('backend refuses no path', 1, run(['backend']).status);

// ---------------------------------------------------------------- verdict
const planDir = fs.mkdtempSync(path.join(os.tmpdir(), 'state-move-plan-'));
const planFile = (changes) => {
	const file = path.join(planDir, `plan-${Math.random().toString(36).slice(2)}.json`);
	fs.writeFileSync(file, JSON.stringify({ format_version: '1.2', resource_changes: changes }));
	return file;
};
const rc = (address, actions, mode = 'managed') => ({ address, mode, change: { actions } });
r = run(['verdict', planFile([
	rc('aws_s3_bucket.logs', ['no-op']),
	rc('data.aws_caller_identity.me', ['read'], 'data'),
	rc('aws_iam_role.app', ['update']),
	rc('aws_iam_policy.app', ['delete']),
	rc('aws_sqs_queue.jobs', ['create']),
	rc('aws_lambda_function.api', ['delete', 'create']),
	rc('aws_instance.web["a"]', ['create', 'delete']),
	rc('module.net.aws_vpc.main', ['update'])
])]);
check('verdict lists every change but no-op and reads, one per line', [0, [
	'update\taws_iam_role.app',
	'delete\taws_iam_policy.app',
	'create\taws_sqs_queue.jobs',
	'replace\taws_lambda_function.api',
	'replace\taws_instance.web["a"]',
	'update\tmodule.net.aws_vpc.main'
]], [r.status, r.out.trim().split('\n')]);
r = run(['verdict', planFile([rc('aws_s3_bucket.logs', ['no-op'])])]);
check('verdict prints nothing for a plan with no change', [0, ''], [r.status, r.out]);
r = run(['verdict', planFile([rc('aws_s3_bucket.logs', ['forget'])])]);
check('an action it does not know is named, not dropped', [0, 'forget\taws_s3_bucket.logs\n'], [r.status, r.out]);
check('verdict refuses a file that is not JSON', 1, run(['verdict', path.join(planDir, 'missing.json')]).status);
r = run(['verdict', planFile([rc('aws_s3_bucket.a b', ['delete'])])]);
check('verdict refuses an address it cannot print on one line', 1, r.status);
fs.rmSync(planDir, { recursive: true, force: true });

console.log('');
if (failures === 0) {
	console.log('ALL CASES PASSED');
} else {
	console.log(`${failures} CASE(S) FAILED`);
	process.exit(1);
}
