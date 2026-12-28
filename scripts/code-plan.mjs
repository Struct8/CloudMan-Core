#!/usr/bin/env node
//
// What a `code_import` run publishes about a state's code: the plan of the code
// from no state, redacted, with the files it was planned from.
//
// WHO READS IT. The diagram. It imports the code of a state whose code the
// customer's agent writes (frontend repository,
// docs/codigo-do-agente-pelo-github.md), and checks a new version of that code
// against the one it drew. `plan_result.json` does not answer it: that file
// leaves out the configuration and the planned values, which is where the
// import reads the connections and the fields from.
//
// WHAT LEAVES THE RUNNER, AND WHAT DOES NOT. The file is an artifact of the run,
// readable by whoever reads the Actions of the repository. So:
//
//   - the state never goes: the plan is made from no state, and of `prior_state`
//     only the data sources of DATA_WITH_VALUES stay, the ones that answer a fact
//     about the account and never a secret;
//   - every value the provider or the code marks sensitive becomes `null` in
//     `resource_changes`, `planned_values` and `configuration`, in the root
//     module and in the child ones. `null`, and not a marker: the import copies
//     values into the diagram's fields, and a marker would be applied;
//   - the arguments of the providers (but the region), the arguments of
//     provisioners, the outputs' values and the variables marked sensitive go out
//     altogether. The import reads none of them.
//
// LIMIT, the same as plan_result.json's: a secret in a field nobody marks
// sensitive stays. It is in the repository already, in the code this is about.
//
// A CHANGE OF A SENSITIVE VALUE still has to show: nulled on both sides, a
// password the agent changed without being asked would compare equal. So the
// file carries, per attribute, an HMAC of the value (`sensitive_fingerprints`)
// with a key this run draws, uses on both plans and forgets.
//
// THE CODE STRUCT8 WOULD WRITE (`code.generated` of the manifest). A state whose
// code the customer writes can be handed to Struct8, and before that its generated
// code is compared with theirs: planned from no state like the other one, with the
// same provider versions, and then against a copy of the state. `place` puts it in
// the place of the code, in the copy of the commit that is planned; `on-state` is
// the redaction of the second plan, whose shape is plan_result.json's.
//
// Usage:
//   node code-plan.mjs files <folder>
//       the files of the code and their hashes, as JSON on stdout. Run before
//       `terraform init`, which writes into the folder.
//   node code-plan.mjs publish <plan.json> <files.json> <folder> <commit> <out.json>
//       <plan.json> is `terraform show -json`; <folder> is where init ran, read
//       for the code of the modules it downloaded. STRUCT8_FINGERPRINT_KEY is
//       the key of the fingerprints.
//   node code-plan.mjs place <folder> <lock file>
//       the generated code on stdin, as { "files": { "main.tf": "..." } }.
//   node code-plan.mjs on-state <plan.json> <commit> <out.json>
//   node code-plan.mjs without-imports <folder>
//       takes the import blocks out of the code of a copy planned from no state.

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

/** The files Struct8 and the engine write in a state's folder: not the code. */
const NOT_CODE = new Set([
	'manifest.json',
	'scan_scope.json',
	'.terraform.lock.hcl',
	'generated_resources.json',
	'generated_resources.json.gz',
	'scan_inventory.json',
	'scan_inventory.json.gz',
	'cluster_inventory.json',
	'cluster_inventory.json.gz',
	'.struct8-live.log',
	'struct8_versions_override.tf'
]);
const NOT_CODE_FOLDERS = new Set(['.git', '.terraform', '.external_modules']);

/** The text of a file goes along up to this size, and of all of them up to the second. */
const MAX_FILE = 256 * 1024;
const MAX_TEXT = 8 * 1024 * 1024;

/**
 * The data sources whose values go along. Each answers a fact about the account
 * or is computed from the code, and none can return a secret. One outside the
 * list is published with no value: `aws_ssm_parameter`,
 * `aws_secretsmanager_secret_version` and `terraform_remote_state` read secrets,
 * and the plan JSON does not always mark them.
 */
const DATA_WITH_VALUES = new Set([
	'aws_ami',
	'aws_availability_zone',
	'aws_availability_zones',
	'aws_caller_identity',
	'aws_iam_policy_document',
	'aws_partition',
	'aws_region',
	'aws_route53_zone',
	'aws_subnet',
	'aws_subnets',
	'aws_vpc'
]);

const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const sha256 = (bytes) => crypto.createHash('sha256').update(bytes).digest('hex');

// ---------------------------------------------------------------------------
// The files
// ---------------------------------------------------------------------------

/** Every file of the folder that is the customer's, by path relative to it. */
export function codeFilePaths(folder) {
	const out = [];
	const visit = (relative) => {
		for (const entry of fs.readdirSync(path.join(folder, relative), { withFileTypes: true })) {
			const inside = relative ? `${relative}/${entry.name}` : entry.name;
			// A link leads out of the folder; following one could read anything.
			if (entry.isSymbolicLink()) continue;
			if (entry.isDirectory()) {
				if (!NOT_CODE_FOLDERS.has(entry.name)) visit(inside);
			} else if (entry.isFile() && !(relative === '' && NOT_CODE.has(entry.name))) {
				out.push(inside);
			}
		}
	};
	visit('');
	return out.sort();
}

/** The text of a file, or null for one that is not text or is too large. */
function textOf(bytes) {
	if (bytes.length > MAX_FILE) return null;
	try {
		return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
	} catch {
		return null;
	}
}

/** The text and the hash of every file of the code. */
export function readCodeFiles(folder) {
	const files = {};
	const hashes = {};
	let total = 0;
	for (const relative of codeFilePaths(folder)) {
		const bytes = fs.readFileSync(path.join(folder, relative));
		hashes[relative] = sha256(bytes);
		const text = textOf(bytes);
		// Terraform's own files always go: without one, the code is another code.
		const wanted = /\.tf$/.test(relative) || total + bytes.length <= MAX_TEXT;
		if (text === null || !wanted) continue;
		files[relative] = text;
		total += bytes.length;
	}
	return { files, hashes };
}

/**
 * The code of the modules init downloaded, by their key in
 * `.terraform/modules/modules.json`: the text of their `.tf` files, one after
 * the other. A module of the folder itself is among the files.
 */
export function downloadedModules(folder) {
	const out = {};
	const list = path.join(folder, '.terraform', 'modules', 'modules.json');
	if (!fs.existsSync(list)) return out;
	const root = path.join(path.resolve(folder), '.terraform', 'modules');
	let total = 0;
	for (const { Key: key, Dir: dir } of JSON.parse(fs.readFileSync(list, 'utf-8')).Modules ?? []) {
		const full = path.resolve(folder, dir ?? '.');
		const inside = path.relative(root, full);
		if (!key || inside.startsWith('..') || path.isAbsolute(inside) || !fs.existsSync(full)) continue;
		const text = fs
			.readdirSync(full)
			.filter((name) => name.endsWith('.tf'))
			.sort()
			.map((name) => fs.readFileSync(path.join(full, name), 'utf-8'))
			.join('\n');
		total += text.length;
		if (total > MAX_TEXT) break;
		out[key] = text;
	}
	return out;
}

// ---------------------------------------------------------------------------
// The code Struct8 would write
// ---------------------------------------------------------------------------

/** Terraform's own files. What else the code reads (a script, a template) stays. */
const TERRAFORM_FILE = /\.(tf|tf\.json|tfvars|tfvars\.json)$/;

/** The path of a generated file, or an error: it comes from a manifest anyone who writes to the repository can edit. */
function generatedPath(relative) {
	const steps = relative.split('/');
	const plain = steps.every((s) => s && s !== '.' && s !== '..' && s !== '.terraform' && !/[\\:\0]/.test(s));
	if (!plain || !/\.tf$/.test(relative)) throw new Error(`the generated code has a file the folder does not take: ${relative}`);
	return relative;
}

/**
 * The provider versions a lock file chose, as an override of `required_providers`:
 * two codes planned with two versions of a provider differ by the version too.
 * The local name is the last part of the address, the one the generator writes.
 * Two providers of one name (`a/x`, `b/x`) are left out, for the code to say which.
 */
export function pinnedVersions(lockText) {
	const found = [...lockText.matchAll(/^provider\s+"([^"]+)"\s*\{\s*version\s*=\s*"([^"]+)"/gm)].map(([, source, version]) => ({
		source,
		version,
		name: source.split('/').at(-1)
	}));
	const once = found.filter((p) => found.filter((o) => o.name === p.name).length === 1);
	const entries = once.map((p) => `    ${p.name} = {\n      source  = "${p.source}"\n      version = "${p.version}"\n    }\n`);
	return entries.length ? `terraform {\n  required_providers {\n${entries.join('')}  }\n}\n` : '';
}

/** Puts the generated code in the place of the code of a folder. */
export function placeGeneratedCode(folder, files) {
	const paths = Object.keys(files ?? {}).map(generatedPath);
	if (!paths.length) throw new Error('the manifest brings no generated code');
	for (const relative of codeFilePaths(folder)) if (TERRAFORM_FILE.test(relative)) fs.rmSync(path.join(folder, relative));
	const root = fs.realpathSync(folder);
	for (const relative of paths) {
		const file = path.join(root, relative);
		fs.mkdirSync(path.dirname(file), { recursive: true });
		// A link of the repository can lead out of the copy.
		const inside = path.relative(root, fs.realpathSync(path.dirname(file)));
		if (inside.startsWith('..') || path.isAbsolute(inside)) throw new Error(`the generated file ${relative} would leave the folder`);
		fs.writeFileSync(file, String(files[relative]));
	}
}

// ---------------------------------------------------------------------------
// The import blocks
// ---------------------------------------------------------------------------

/** After a string, a comment or a heredoc that starts at `i`; `i` itself when none does. */
function afterText(text, i) {
	const two = text.slice(i, i + 2);
	if (text[i] === '#' || two === '//') {
		const end = text.indexOf('\n', i);
		return end < 0 ? text.length : end;
	}
	if (two === '/*') {
		const end = text.indexOf('*/', i + 2);
		return end < 0 ? text.length : end + 2;
	}
	if (two === '<<') {
		const open = /^<<-?([\p{L}_][\p{L}\p{N}_-]*)[^\S\n]*\n/u.exec(text.slice(i, i + 300));
		if (!open) return i;
		for (let line = i + open[0].length; line < text.length; ) {
			const end = text.indexOf('\n', line);
			const stop = end < 0 ? text.length : end;
			if (text.slice(line, stop).trim() === open[1]) return stop;
			line = stop + 1;
		}
		return text.length;
	}
	if (text[i] !== '"') return i;
	for (let at = i + 1; at < text.length; at++) {
		if (text[at] === '\\') at++;
		else if (text[at] === '"') return at + 1;
		// `$${` is the text `${`; `${` opens an expression, which can hold strings.
		else if (/^(\$\$|%%)\{/.test(text.slice(at, at + 3))) at += 2;
		else if (/^[$%]\{/.test(text.slice(at, at + 2))) at = afterBraces(text, at + 1) - 1;
	}
	return text.length;
}

/** After the brace that closes the one at `i`, or the end of the text. */
function afterBraces(text, i) {
	let depth = 0;
	while (i < text.length) {
		const next = afterText(text, i);
		if (next > i) {
			i = next;
			continue;
		}
		if (text[i] === '{') depth++;
		else if (text[i] === '}' && --depth === 0) return i + 1;
		i++;
	}
	return text.length;
}

/**
 * A `.tf` file without its import blocks. The lines they took stay, empty, for
 * an error of Terraform to name the line of the customer's file.
 */
export function withoutImportBlocks(text) {
	let out = '';
	let kept = 0;
	let i = 0;
	while (i < text.length) {
		const next = afterText(text, i);
		if (next > i) {
			i = next;
			continue;
		}
		// At the root of the file, where only blocks are: everything in braces is skipped.
		const open = /^import[^\S\n]*\{/.exec(text.slice(i, i + 100));
		if (open && !/[\p{L}\p{N}_-]/u.test(text[i - 1] ?? '')) {
			const end = afterBraces(text, i + open[0].length - 1);
			out += text.slice(kept, i) + text.slice(i, end).replace(/[^\r\n]/g, '');
			kept = i = end;
		} else i = text[i] === '{' ? afterBraces(text, i) : i + 1;
	}
	return out + text.slice(kept);
}

/**
 * Takes the import blocks out of the code of a folder. An import is a question
 * about the state and the account. In a plan from no state, an id that refers to
 * another resource is unknown and Terraform refuses the plan, and with any other
 * id the resource comes with the values the account has, and not as the code
 * declares it. Terraform takes the block in the root module only.
 */
export function removeImportBlocks(folder) {
	for (const entry of fs.readdirSync(folder, { withFileTypes: true })) {
		const file = path.join(folder, entry.name);
		if (!entry.isFile() || !/\.tf(\.json)?$/.test(entry.name)) continue;
		const text = fs.readFileSync(file, 'utf-8');
		let now = text;
		if (entry.name.endsWith('.tf')) now = withoutImportBlocks(text);
		else {
			try {
				const { import: imports, ...rest } = JSON.parse(text);
				if (imports !== undefined) now = JSON.stringify(rest, null, 2);
			} catch {
				// Terraform says what is wrong with the file.
			}
		}
		if (now !== text) fs.writeFileSync(file, now);
	}
}

// ---------------------------------------------------------------------------
// The redaction
// ---------------------------------------------------------------------------

/** A value with what `sensitive` marks turned into null. */
export function strip(value, sensitive) {
	if (sensitive === true) return null;
	if (isObject(sensitive) && isObject(value)) {
		return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, strip(v, sensitive[k])]));
	}
	if (Array.isArray(sensitive) && Array.isArray(value)) return value.map((v, i) => strip(v, sensitive[i]));
	return value;
}

/** Whether anything in a tree of marks is marked. */
function marksAny(sensitive) {
	if (sensitive === true) return true;
	return sensitive !== null && typeof sensitive === 'object' && Object.values(sensitive).some(marksAny);
}

/** The literals of an expression of the configuration, with what `sensitive` marks turned into null. */
function stripExpression(expression, sensitive) {
	if (!marksAny(sensitive)) return expression;
	if (Array.isArray(expression)) {
		return expression.map((e, i) =>
			stripExpression(e, sensitive === true ? true : Array.isArray(sensitive) ? sensitive[i] : undefined)
		);
	}
	if (!isObject(expression)) return expression;
	if ('constant_value' in expression) return { ...expression, constant_value: strip(expression.constant_value, sensitive) };
	// An expression that refers to something holds no value.
	if (Array.isArray(expression.references)) return expression;
	return Object.fromEntries(
		Object.entries(expression).map(([k, e]) => [
			k,
			stripExpression(e, sensitive === true ? true : isObject(sensitive) ? sensitive[k] : undefined)
		])
	);
}

/** `module.a["x"].aws_y.z[0]` -> `module.a.aws_y.z`. */
export function blockOf(address) {
	return address.replace(/\[(?:"(?:[^"\\]|\\.)*"|[^\]]*)\]/g, '');
}

/** The marks of every block of the configuration, by its address: of its instances, before and after. */
function marksByBlock(plan) {
	const out = new Map();
	for (const rc of plan.resource_changes ?? []) {
		const block = blockOf(rc.address);
		const list = out.get(block) ?? [];
		list.push(rc.change?.after_sensitive, rc.change?.before_sensitive);
		out.set(block, list);
	}
	return out;
}

/** A variable block with no default when it is sensitive. */
function stripVariables(variables) {
	return Object.fromEntries(
		Object.entries(variables ?? {}).map(([name, v]) => {
			if (!v?.sensitive) return [name, v];
			const { default: _default, ...rest } = v;
			return [name, rest];
		})
	);
}

function stripConfigModule(module, prefix, marks) {
	if (!isObject(module)) return module;
	const out = { ...module };
	if (module.variables) out.variables = stripVariables(module.variables);
	if (module.outputs) {
		out.outputs = Object.fromEntries(
			Object.entries(module.outputs).map(([name, o]) => [
				name,
				o?.sensitive && o.expression ? { ...o, expression: stripExpression(o.expression, true) } : o
			])
		);
	}
	if (module.resources) {
		out.resources = module.resources.map((resource) => {
			const { provisioners: _provisioners, ...rest } = resource;
			let expressions = rest.expressions;
			for (const sensitive of marks.get(`${prefix}${resource.address}`) ?? []) {
				expressions = stripExpression(expressions, sensitive);
			}
			return expressions === undefined ? rest : { ...rest, expressions };
		});
	}
	if (module.module_calls) {
		out.module_calls = Object.fromEntries(
			Object.entries(module.module_calls).map(([name, call]) => {
				const declared = call?.module?.variables ?? {};
				const expressions = call?.expressions
					? Object.fromEntries(
							Object.entries(call.expressions).map(([k, e]) => [k, stripExpression(e, declared[k]?.sensitive === true)])
						)
					: undefined;
				return [
					name,
					{
						...call,
						...(expressions ? { expressions } : {}),
						...(call?.module ? { module: stripConfigModule(call.module, `${prefix}module.${name}.`, marks) } : {})
					}
				];
			})
		);
	}
	return out;
}

/** The providers of the configuration with no argument but the region. */
function stripProviders(providers) {
	return Object.fromEntries(
		Object.entries(providers ?? {}).map(([key, p]) => {
			const { expressions, ...rest } = p ?? {};
			return [key, { ...rest, ...(expressions?.region ? { expressions: { region: expressions.region } } : {}) }];
		})
	);
}

/** A module of `planned_values`, its values stripped by its own marks and by the changes'. */
function stripValuesModule(module, marksOf) {
	if (!isObject(module)) return module;
	const out = { ...module };
	if (module.resources) {
		out.resources = module.resources.map((r) => ({
			...r,
			values: strip(strip(r.values, r.sensitive_values), marksOf.get(r.address))
		}));
	}
	if (module.child_modules) out.child_modules = module.child_modules.map((m) => stripValuesModule(m, marksOf));
	return out;
}

/** A module of `prior_state` with the data sources whose values go along, or null when it has none. */
function dataOfModule(module) {
	if (!isObject(module)) return null;
	const resources = (module.resources ?? [])
		.filter((r) => r?.mode === 'data' && DATA_WITH_VALUES.has(r.type))
		.map((r) => ({ ...r, values: strip(r.values, r.sensitive_values) }));
	const children = (module.child_modules ?? []).map(dataOfModule).filter(Boolean);
	if (!resources.length && !children.length) return null;
	return {
		...(module.address ? { address: module.address } : {}),
		...(resources.length ? { resources } : {}),
		...(children.length ? { child_modules: children } : {})
	};
}

/** A value with its keys in order, so the same value always reads the same. */
function ordered(value) {
	if (Array.isArray(value)) return value.map(ordered);
	if (!isObject(value)) return value;
	return Object.fromEntries(Object.keys(value).sort().map((k) => [k, ordered(value[k])]));
}

/** By resource, per attribute that holds something sensitive: the HMAC of its value. */
export function sensitiveFingerprints(plan, key) {
	const out = {};
	for (const rc of plan.resource_changes ?? []) {
		if (rc.mode !== 'managed' || !isObject(rc.change?.after)) continue;
		const marks = rc.change.after_sensitive;
		for (const [name, value] of Object.entries(rc.change.after)) {
			if (value === null || !marksAny(marks === true ? true : marks?.[name])) continue;
			(out[rc.address] ??= {})[name] = crypto
				.createHmac('sha256', key)
				.update(JSON.stringify(ordered(value)))
				.digest('hex');
		}
	}
	return out;
}

/** The plan as it may leave the runner. */
export function redactPlan(plan) {
	const marksOf = new Map((plan.resource_changes ?? []).map((rc) => [rc.address, rc.change?.after_sensitive]));
	const strippedChange = (rc) => ({
		...rc,
		change: {
			...rc.change,
			before: strip(rc.change?.before, rc.change?.before_sensitive),
			after: strip(rc.change?.after, rc.change?.after_sensitive)
		}
	});
	const sensitiveVariables = plan.configuration?.root_module?.variables ?? {};
	const data = dataOfModule(plan.prior_state?.values?.root_module);
	const { provider_config: providers, root_module: rootModule, ...configuration } = plan.configuration ?? {};
	return {
		format_version: plan.format_version,
		terraform_version: plan.terraform_version,
		timestamp: plan.timestamp,
		variables: Object.fromEntries(
			Object.entries(plan.variables ?? {}).filter(([name]) => !sensitiveVariables[name]?.sensitive)
		),
		planned_values: { root_module: stripValuesModule(plan.planned_values?.root_module ?? {}, marksOf) },
		resource_changes: (plan.resource_changes ?? []).map(strippedChange),
		...(data ? { prior_state: { format_version: plan.prior_state.format_version, values: { root_module: data } } } : {}),
		configuration: {
			...configuration,
			provider_config: stripProviders(providers),
			root_module: stripConfigModule(rootModule ?? {}, '', marksByBlock(plan))
		}
	};
}

/** The whole file. */
export function codePlan({ plan, code, modules, commit, key }) {
	return {
		struct8_code_plan: 1,
		timestamp: plan.timestamp ?? new Date().toISOString(),
		commit,
		plan: redactPlan(plan),
		sensitive_fingerprints: sensitiveFingerprints(plan, key),
		files: code.files,
		hashes: code.hashes,
		module_files: modules
	};
}

/** Adds to `out` every text a tree of marks covers. */
function sensitiveTexts(value, sensitive, out) {
	if (value === null || value === undefined || !marksAny(sensitive)) return;
	if (typeof value === 'string') out.add(value);
	else if (typeof value === 'object') {
		for (const [k, v] of Object.entries(value)) sensitiveTexts(v, sensitive === true ? true : sensitive[k], out);
	}
}

/**
 * What the generated code would do to the resources of the state: each change, with
 * every sensitive value replaced as plan_result.json replaces it (pipeline.sh). A
 * marker says whether the value is the same on both sides, which is the question here.
 * Terraform does not mark the copy a resource keeps of a sensitive value in another of
 * its attributes, and a state holds those copies, so an equal text is replaced too.
 *
 * `struct8_generated_plan` tells this file from plan_result.json: a server that does
 * not know this name answers with that one, and there the code of the customer changes
 * nothing, which read as this file would say that the generated code changes nothing.
 */
export function planOnState(plan, commit) {
	const same = (a, b) => JSON.stringify(ordered(a ?? null)) === JSON.stringify(ordered(b ?? null));
	const secrets = new Set();
	for (const { change } of plan.resource_changes ?? []) {
		sensitiveTexts(change?.before, change?.before_sensitive, secrets);
		sensitiveTexts(change?.after, change?.after_sensitive, secrets);
	}
	const redact = (value, twin, sensitive, side) => {
		if (sensitive === true || (typeof value === 'string' && secrets.has(value))) {
			return same(value, twin) ? '__REDACTED_SAME__' : `__REDACTED_${side}__`;
		}
		if (isObject(value)) {
			return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, redact(v, isObject(twin) ? twin[k] : null, sensitive?.[k], side)]));
		}
		if (Array.isArray(value)) return value.map((v, i) => redact(v, Array.isArray(twin) ? twin[i] : null, sensitive?.[i], side));
		return value;
	};
	return {
		struct8_generated_plan: 1,
		terraform_version: plan.terraform_version,
		timestamp: plan.timestamp ?? new Date().toISOString(),
		commit,
		resource_changes: (plan.resource_changes ?? [])
			.filter((rc) => rc.mode === 'managed')
			.map((rc) => ({
				...rc,
				change: {
					...rc.change,
					before: redact(rc.change?.before, rc.change?.after, rc.change?.before_sensitive, 'BEFORE'),
					after: redact(rc.change?.after, rc.change?.before, rc.change?.after_sensitive, 'AFTER')
				}
			}))
	};
}

function main() {
	const [command, ...args] = process.argv.slice(2);
	if (command === 'files' && args.length === 1) {
		process.stdout.write(JSON.stringify(readCodeFiles(args[0])));
		return;
	}
	if (command === 'publish' && args.length === 5) {
		const [planPath, filesPath, folder, commit, out] = args;
		const key = process.env.STRUCT8_FINGERPRINT_KEY;
		if (!key) throw new Error('STRUCT8_FINGERPRINT_KEY is not set.');
		const answer = codePlan({
			plan: JSON.parse(fs.readFileSync(planPath, 'utf-8')),
			code: JSON.parse(fs.readFileSync(filesPath, 'utf-8')),
			modules: downloadedModules(folder),
			commit,
			key
		});
		fs.writeFileSync(out, JSON.stringify(answer));
		return;
	}
	if (command === 'place' && args.length === 2) {
		const [folder, lock] = args;
		placeGeneratedCode(folder, JSON.parse(fs.readFileSync(0, 'utf-8')).files);
		if (fs.existsSync(lock)) {
			const text = fs.readFileSync(lock, 'utf-8');
			fs.writeFileSync(path.join(folder, '.terraform.lock.hcl'), text);
			fs.writeFileSync(path.join(folder, 'struct8_versions_override.tf'), pinnedVersions(text));
		}
		return;
	}
	if (command === 'on-state' && args.length === 3) {
		const [planPath, commit, out] = args;
		fs.writeFileSync(out, JSON.stringify(planOnState(JSON.parse(fs.readFileSync(planPath, 'utf-8')), commit)));
		return;
	}
	if (command === 'without-imports' && args.length === 1) {
		removeImportBlocks(args[0]);
		return;
	}
	throw new Error(
		'usage: code-plan.mjs files <folder> | publish <plan.json> <files.json> <folder> <commit> <out.json> | ' +
			'place <folder> <lock file> | on-state <plan.json> <commit> <out.json> | without-imports <folder>'
	);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	try {
		main();
	} catch (error) {
		console.error(`code-plan: ${error instanceof Error ? error.message : error}`);
		process.exit(1);
	}
}
