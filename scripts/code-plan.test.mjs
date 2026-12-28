// Exercises code-plan.mjs (what a `code_import` run publishes) and
// check-code-files.mjs (the code an apply may apply).
//
// The question that matters most: no value the provider or the code marks
// sensitive is in what leaves the runner. So every secret of the plan below
// holds the same text, and the whole answer is searched for it.
//
// Usage:
//   node scripts/code-plan.test.mjs

import { blockOf, codePlan, pinnedVersions, placeGeneratedCode, planOnState, readCodeFiles, redactPlan, sensitiveFingerprints, strip, withoutImportBlocks, removeImportBlocks } from './code-plan.mjs';
import { differences } from './check-code-files.mjs';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

let failures = 0;
function check(label, condition, detail) {
	console.log(`${condition ? 'PASS' : 'FAIL'} - ${label}`);
	if (!condition) {
		if (detail !== undefined) console.log(`         ${JSON.stringify(detail)}`);
		failures++;
	}
}
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

const SECRET = 'hunter2';

const plan = {
	format_version: '1.2',
	terraform_version: '1.5.7',
	timestamp: '2026-12-11T10:00:00Z',
	variables: { region: { value: 'us-east-1' }, password: { value: SECRET } },
	planned_values: {
		outputs: { dsn: { sensitive: true, value: SECRET } },
		root_module: {
			resources: [
				{ address: 'aws_db_instance.main', mode: 'managed', type: 'aws_db_instance', name: 'main', values: { identifier: 'main', password: SECRET }, sensitive_values: { password: true } },
				// The mark is only on the change.
				{ address: 'aws_x.y', mode: 'managed', type: 'aws_x', name: 'y', values: { token: SECRET }, sensitive_values: {} }
			],
			child_modules: [
				{ address: 'module.db["a.b[0]"]', resources: [{ address: 'module.db["a.b[0]"].aws_db_instance.this', mode: 'managed', type: 'aws_db_instance', name: 'this', values: { master: [{ password: SECRET, user: 'u' }] }, sensitive_values: { master: [{ password: true }] } }] }
			]
		}
	},
	resource_changes: [
		{ address: 'aws_db_instance.main', mode: 'managed', type: 'aws_db_instance', name: 'main', change: { actions: ['create'], before: null, after: { identifier: 'main', password: SECRET }, after_unknown: { arn: true }, before_sensitive: false, after_sensitive: { password: true } } },
		{ address: 'aws_x.y', mode: 'managed', type: 'aws_x', name: 'y', change: { actions: ['create'], before: null, after: { token: SECRET }, after_sensitive: { token: true } } },
		{ address: 'module.db["a.b[0]"].aws_db_instance.this', mode: 'managed', type: 'aws_db_instance', name: 'this', change: { actions: ['create'], before: null, after: { master: [{ password: SECRET, user: 'u' }] }, after_sensitive: { master: [{ password: true }] } } }
	],
	prior_state: {
		format_version: '1.0',
		values: {
			outputs: { dsn: { value: SECRET } },
			root_module: {
				resources: [
					{ address: 'aws_db_instance.old', mode: 'managed', type: 'aws_db_instance', name: 'old', values: { password: SECRET } },
					{ address: 'data.aws_caller_identity.me', mode: 'data', type: 'aws_caller_identity', name: 'me', values: { account_id: '111111111111' } },
					{ address: 'data.aws_ssm_parameter.p', mode: 'data', type: 'aws_ssm_parameter', name: 'p', values: { insecure_value: SECRET } },
					{ address: 'data.terraform_remote_state.s', mode: 'data', type: 'terraform_remote_state', name: 's', values: { outputs: { a: SECRET } } }
				]
			}
		}
	},
	output_changes: { dsn: { after: SECRET } },
	configuration: {
		provider_config: { aws: { name: 'aws', expressions: { region: { constant_value: 'us-east-1' }, secret_key: { constant_value: SECRET } } } },
		root_module: {
			variables: { region: { default: 'us-east-1' }, password: { default: SECRET, sensitive: true } },
			outputs: { dsn: { sensitive: true, expression: { constant_value: SECRET } } },
			resources: [
				{ address: 'aws_db_instance.main', mode: 'managed', type: 'aws_db_instance', name: 'main', expressions: { identifier: { constant_value: 'main' }, password: { constant_value: SECRET } }, provisioners: [{ type: 'local-exec', expressions: { command: { constant_value: `echo ${SECRET}` } } }] },
				{ address: 'aws_x.y', mode: 'managed', type: 'aws_x', name: 'y', expressions: { token: { references: ['var.password'] } } }
			],
			module_calls: {
				db: {
					source: './db',
					expressions: { size: { constant_value: 'small' }, password: { constant_value: SECRET } },
					module: {
						variables: { size: {}, password: { sensitive: true, default: SECRET } },
						resources: [{ address: 'aws_db_instance.this', mode: 'managed', type: 'aws_db_instance', name: 'this', expressions: { master: [{ password: { constant_value: SECRET }, user: { constant_value: 'u' } }] } }]
					}
				}
			}
		}
	}
};
const before = JSON.stringify(plan);

// --- The redaction ------------------------------------------------------------
{
	const out = codePlan({ plan, code: { files: { 'main.tf': 'locals {}' }, hashes: { 'main.tf': 'x' } }, modules: {}, commit: 'abc', key: 'k' });
	const text = JSON.stringify(out);
	const at = text.indexOf(SECRET);
	check('no sensitive value is in the file', at === -1, text.slice(Math.max(0, at - 200), at + 20));
	check('the plan given is left as it was', JSON.stringify(plan) === before);

	const p = out.plan;
	const main = p.resource_changes[0].change;
	check('a sensitive attribute is null, and its mark stays', main.after.password === null && main.after_sensitive.password === true, main);
	check('one nobody marks stays', main.after.identifier === 'main');
	check('what only the apply knows stays marked', main.after_unknown.arn === true);
	const nested = p.resource_changes[2].change.after;
	check('inside a block, only the sensitive argument goes', same(nested, { master: [{ password: null, user: 'u' }] }), nested);
	check('planned_values follow the marks of the change too', p.planned_values.root_module.resources[1].values.token === null);
	check('no output value goes', p.planned_values.outputs === undefined && p.output_changes === undefined);

	const c = p.configuration;
	check('a provider keeps its region only', same(c.provider_config.aws.expressions, { region: { constant_value: 'us-east-1' } }), c.provider_config);
	check('a provisioner does not go', c.root_module.resources[0].provisioners === undefined);
	check('a literal in a sensitive argument is null', c.root_module.resources[0].expressions.password.constant_value === null);
	check('and the argument beside it stays', c.root_module.resources[0].expressions.identifier.constant_value === 'main');
	check('a reference stays', same(c.root_module.resources[1].expressions.token.references, ['var.password']));
	const child = c.root_module.module_calls.db;
	check('in a module, by the block of its instances', same(child.module.resources[0].expressions.master, [{ password: { constant_value: null }, user: { constant_value: 'u' } }]), child.module.resources[0]);
	check('a sensitive variable of a module: not the literal, not the default', child.expressions.password.constant_value === null && !('default' in child.module.variables.password));
	check('the others stay', child.expressions.size.constant_value === 'small' && c.root_module.variables.region.default === 'us-east-1');
	check('a sensitive variable has no value', same(Object.keys(p.variables), ['region']));

	const data = p.prior_state.values.root_module.resources.map((r) => r.address);
	check('of the prior state, only the data sources that answer facts', same(data, ['data.aws_caller_identity.me']), data);
	check('a plan with none has no prior state', redactPlan({ ...plan, prior_state: undefined }).prior_state === undefined);
}

// --- The fingerprints -----------------------------------------------------------
{
	const a = sensitiveFingerprints(plan, 'k');
	check('one per sensitive attribute', same(Object.keys(a), plan.resource_changes.map((r) => r.address)) && same(Object.keys(a['aws_db_instance.main']), ['password']), a);
	check('the same value, the same fingerprint', same(a, sensitiveFingerprints(JSON.parse(before), 'k')));
	const changed = JSON.parse(before);
	changed.resource_changes[0].change.after.password = 'other';
	const b = sensitiveFingerprints(changed, 'k');
	check('another value, another one', a['aws_db_instance.main'].password !== b['aws_db_instance.main'].password && a['aws_x.y'].token === b['aws_x.y'].token);
	check('another run, another one', a['aws_x.y'].token !== sensitiveFingerprints(plan, 'j')['aws_x.y'].token);
	const reordered = JSON.parse(before);
	reordered.resource_changes[2].change.after.master = [{ user: 'u', password: SECRET }];
	check('the order of the keys does not count', same(sensitiveFingerprints(reordered, 'k'), a));
}

check('strip: the whole value', strip({ a: 1 }, true) === null);
check('strip: a list by its items', same(strip(['a', 'b'], [false, true]), ['a', null]));
check('blockOf: an instance key with brackets and quotes in it', blockOf('module.a["x[\\"]"].aws_y.z[0]') === 'module.a.aws_y.z');

// --- The files --------------------------------------------------------------------
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'code-plan-'));
try {
	const write = (name, content) => {
		fs.mkdirSync(path.dirname(path.join(work, name)), { recursive: true });
		fs.writeFileSync(path.join(work, name), content);
	};
	write('main.tf', 'locals {\n  a = "é"\n}\n');
	write('modules/net/main.tf', 'variable "v" {}\n');
	write('boot.sh', 'echo\n');
	write('logo.png', Buffer.from([0x89, 0x50, 0xff, 0xfe]));
	write('manifest.json', '{}');
	write('.terraform.lock.hcl', '');
	write('.terraform/modules/x/main.tf', 'locals {}\n');
	write('modules/net/manifest.json', '{}');

	const { files, hashes } = readCodeFiles(work);
	check('the files of the code, without the ones Struct8 and init write', same(Object.keys(hashes), ['boot.sh', 'logo.png', 'main.tf', 'modules/net/main.tf', 'modules/net/manifest.json']), Object.keys(hashes));
	check('the text of the ones that are text', files['main.tf'].includes('é') && files['logo.png'] === undefined);

	// --- What an apply may apply ---------------------------------------------------
	const why = (expected) => differences(work, expected).map((d) => `${d.file} ${d.why}`);
	check('the code the check saw', same(why(hashes), []));
	check('a file that differs', same(why({ ...hashes, 'main.tf': 'x' }), ['main.tf changed']));
	check('a file that is gone', same(why({ ...hashes, 'gone.tf': 'x' }), ['gone.tf missing']));
	const { 'modules/net/main.tf': _, ...fewer } = hashes;
	check('a Terraform file the check did not see', same(why(fewer), ['modules/net/main.tf new']));
	const { 'boot.sh': __, ...noScript } = hashes;
	check('another new file is not refused', same(why(noScript), []));

	const script = fileURLToPath(new URL('./check-code-files.mjs', import.meta.url));
	const run = (input) => spawnSync(process.execPath, [script, work], { input, encoding: 'utf-8' });
	const accepted = run(JSON.stringify(hashes));
	check('accepted: exit 0, nothing said', accepted.status === 0 && accepted.stdout === '', accepted);
	const refused = run(JSON.stringify({ ...hashes, 'main.tf': 'x' }));
	check('refused: exit 1, an Error line first, the file named', refused.status === 1 && refused.stdout.startsWith('Error:') && refused.stdout.includes('main.tf (changed)'), refused);
	for (const bad of ['', '{', '[]', '{}', 'null']) {
		const answer = run(bad);
		check(`a list that cannot be read (${bad || 'empty'}) refuses`, answer.status === 2 && answer.stdout.startsWith('Error:'), answer);
	}

	// --- The code Struct8 would write ----------------------------------------------
	write('terraform.tfvars', 'v = 1\n');
	write('modules/net/extra.tf.json', '{}');
	const refusedPath = (name) => {
		try {
			placeGeneratedCode(work, { [name]: '' });
			return false;
		} catch {
			return fs.existsSync(path.join(work, 'main.tf'));
		}
	};
	for (const bad of ['../main.tf', '/main.tf', 'a/../../main.tf', 'a\\b.tf', 'C:/x.tf', '.terraform/x.tf', 'boot.sh', '']) {
		check(`a generated file at "${bad}" is refused, and the code stays`, refusedPath(bad));
	}
	placeGeneratedCode(work, { 'main.tf': '# ours\n', 'modules/ours/main.tf': '# module\n' });
	const now = readCodeFiles(work);
	check('the generated code takes the place of every Terraform file, and what the code reads stays', same(Object.keys(now.hashes), ['boot.sh', 'logo.png', 'main.tf', 'modules/net/manifest.json', 'modules/ours/main.tf']), Object.keys(now.hashes));
	check('with its own text', now.files['main.tf'] === '# ours\n');
} finally {
	fs.rmSync(work, { recursive: true, force: true });
}

const locked = (source, version) => `provider "registry.terraform.io/${source}" {\n  version     = "${version}"\n  constraints = ">= 1.0.0"\n  hashes = []\n}\n`;
const pins = pinnedVersions(locked('hashicorp/aws', '6.1.0') + locked('a/x', '1.0.0') + locked('b/x', '2.0.0'));
check('the versions of the lock file, exact', pins.includes('aws = {\n      source  = "registry.terraform.io/hashicorp/aws"\n      version = "6.1.0"'), pins);
check('and not of two providers with one name', !/\bx = /.test(pins));
check('a lock file with no provider pins nothing', pinnedVersions('') === '');

const change = (before, after, before_sensitive, after_sensitive) => ({ address: 'aws_x.y', mode: 'managed', change: { actions: ['update'], before, after, before_sensitive, after_sensitive } });
const onState = planOnState({ terraform_version: '1.5.7', prior_state: { password: SECRET }, resource_changes: [
	change({ p: SECRET, q: { r: SECRET }, n: 1, copy: [SECRET] }, { p: SECRET, q: { r: 'new' }, n: 2, copy: [SECRET] }, { p: true, q: { r: true } }, { p: true, q: { r: true } }),
	{ address: 'data.aws_x.z', mode: 'data', change: { after: SECRET } }
] }, 'abc');
const { before: was, after: is } = onState.resource_changes[0].change;
check('against the state: a sensitive value that stays', was.p === '__REDACTED_SAME__' && is.p === '__REDACTED_SAME__');
check('one that changes', was.q.r === '__REDACTED_BEFORE__' && is.q.r === '__REDACTED_AFTER__');
check('and the rest as it is', was.n === 1 && is.n === 2);
check('the copy of a sensitive value, which Terraform does not mark', is.copy[0] === '__REDACTED_SAME__', is);
check('with a mark no other file has, and no secret', onState.struct8_generated_plan === 1 && onState.commit === 'abc' && !JSON.stringify(onState).includes(SECRET), onState);

// The import blocks, out of a code planned from no state.
const IMPORT = 'import {\n  to = aws_x.y["}"]\n  id = "${aws_x.z.id}/${lookup({ a = "}" }, "a")}" # }\n}';
const blank = '\n'.repeat(IMPORT.split('\n').length - 1);
const around = (block) => `resource "aws_x" "y" {\n  text = "$\${ {"\n  doc = <<-EOT\n    import {\n    { "\n  EOT\n}\n${block}\n# import {\n/* import { */\noutput "import" { value = 1 }\n`;
check('an import block leaves, with its lines', withoutImportBlocks(around(IMPORT)) === around(blank), withoutImportBlocks(around(IMPORT)));
check('and nothing else does', withoutImportBlocks(around('')) === around(''));
check('one in a single line, and with for_each', withoutImportBlocks('import { for_each = { a = "1" }\n to = aws_x.y[each.key]\n id = each.value }\nlocals {}\n') === '\n\n\nlocals {}\n');
check('one of each two together', withoutImportBlocks(`${IMPORT}\n${IMPORT}\nlocals {}\n`) === `${blank}\n${blank}\nlocals {}\n`);
check('the line endings of the file stay', withoutImportBlocks('import {\r\n  id = "a"\r\n}\r\nlocals {}\r\n') === '\r\n\r\n\r\nlocals {}\r\n');
check('a nested block or an argument named import stays', ((t) => withoutImportBlocks(t) === t)('module "a" {\n  import {\n  }\n  x = { import = {} }\n}\nmy-import {\n}\n'));
const imports = fs.mkdtempSync(path.join(os.tmpdir(), 'code-imports-'));
try {
	fs.writeFileSync(path.join(imports, 'a.tf.json'), JSON.stringify({ import: [{ to: 'aws_x.y', id: '1' }], locals: { b: 1 } }));
	fs.writeFileSync(path.join(imports, 'broken.tf.json'), '{ "import": ');
	fs.writeFileSync(path.join(imports, 'notes.md'), IMPORT);
	removeImportBlocks(imports);
	const read = (name) => fs.readFileSync(path.join(imports, name), 'utf-8');
	check('the JSON form too', same(JSON.parse(read('a.tf.json')), { locals: { b: 1 } }));
	check('a file that does not parse, or is not code, stays', read('broken.tf.json') === '{ "import": ' && read('notes.md') === IMPORT);
} finally {
	fs.rmSync(imports, { recursive: true, force: true });
}

console.log(failures ? `\n${failures} FAIL` : '\nALL PASS');
process.exit(failures ? 1 : 0);
