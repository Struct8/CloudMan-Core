#!/usr/bin/env bash
#
# Corpo do step "Executar Pipeline Modular" do engine.yml.
#
# POR QUE ESTE CODIGO NAO MORA NO `run:` DO WORKFLOW:
# O runner ECOA o bloco run: inteiro no topo do log do step, dentro de um
# ##[group]. Com o script inline isso eram 523 linhas de codigo-fonte antes da
# primeira linha de saida real (eram 339 em 12/07/2026 -- cresceu 54% em duas
# semanas). Como arquivo, o eco vira uma linha e a saida do pipeline passa a ser
# a primeira coisa visivel no log.
#
# Efeito colateral bem-vindo: o bloco run: deixa de ter tamanho relevante, entao
# o teto de 21000 caracteres para expressoes do GitHub (que ja quebrou este
# workflow uma vez, com "Exceeded max expression length 21000") deixa de existir
# como restricao ao editar este arquivo.
#
# Entradas vem por env, declaradas no step: GH_CLONE_TOKEN, LOGIN_REGION,
# SECRETS_CONTEXT, GH_TOKEN, MANIFEST_PATH_INPUT.
# SECRETS_CONTEXT and GH_CLONE_TOKEN are un-exported right after set -eo (see there).

# ==============================================================================
# CONFIGURAÇÕES E CORES
# ==============================================================================
# -e e -o pipefail reproduzem EXATAMENTE o shell que o Actions usava quando
# este script vivia dentro do bloco run: (bash --noprofile --norc -e -o
# pipefail). Sem o -e aqui, comando que falha deixaria de abortar o step e a
# mudanca de arquivo teria alterado a semantica de falha do pipeline inteiro.
set -eo pipefail
export LC_ALL=C.UTF-8   # >>> NOVO — garante que `grep -P` (usado no backstop de lock) funcione, independente do locale padrão do runner

# ------------------------------------------------------------------------------
# THE SECRETS STAY IN THIS SHELL AND OUT OF EVERY CHILD PROCESS.
#
# SECRETS_CONTEXT is a JSON object of secret name -> value. Since 2026-11-09 the
# step that runs this script builds it from the secret slots of engine.yml, so
# it holds only the secrets Struct8 created in the caller's repository; a
# workflow written before the slots still passes every secret of the
# repository in one object (`toJSON(secrets)`). Either way the names the
# manifest asks for (AUTH_CLOUDFLARE_<account>, or a `secret_name` the customer
# chose) are keys of this object. What was never needed is the step's `env:`
# EXPORTING it: `terraform`, every provider
# plugin, `git`, `aws`, `gh` and any `local-exec` a plan runs (the AWS
# generator emits one for the ECS cleanup) inherited the whole blob.
#
# `export -n` keeps the value as a plain shell variable -- the lookups below
# (`echo "$SECRETS_CONTEXT" | jq ...`, here and in the sourced
# scripts/auth/*.sh) read it exactly as before -- and removes it from the
# environment handed to child processes. Same for GH_CLONE_TOKEN, which is only
# ever spliced into a clone URL. GH_TOKEN stays exported on purpose: `gh` is a
# child process and reads it from the environment.
#
# What a child still sees is what its provider needs and nothing else:
# CLOUDFLARE_API_TOKEN for the account the state uses, AWS credentials through
# named profiles. Audit of 2026-09-04, medium finding.
# ------------------------------------------------------------------------------
export -n SECRETS_CONTEXT GH_CLONE_TOKEN
# The same blob under the name the action's input would have, should a runner
# ever export composite inputs as INPUT_* (GitHub documents that it does not).
# A no-op on every runner today; here so `.github/actions/engine-run` cannot
# reopen the finding above by a change outside this repository.
unset INPUT_SECRETS_JSON

echo "🕐 Step started at $(date -u '+%H:%M:%S') UTC"

BLUE='\033[0;34m'
CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'

# >>> NOVO — Camada "marcação de dono": grava no hostname do runner o ID
# desta run do Actions. O Terraform tira o campo Info.Who do lock de
# usuário@hostname (não existe flag pra injetar metadado direto), então
# esse truque deixa todo lock criado por este job identificável depois.
# Runners hospedados do GitHub têm sudo sem senha.
#
# A runner the customer's repository names (the CodeBuild project of
# `.github/actions/engine-run`) runs the job as root, in a container: there the
# command goes without sudo, which the image may not even have, and it only
# takes with the project in privileged mode. Read back either way, because the
# tag is what lets a later run confirm through the API that the owner of a lock
# has finished -- and on a runner whose cleanup step a cancellation can skip,
# that check is the only thing that ever releases the lock.
RUN_TAG="gh-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
if [ "$(id -u)" -eq 0 ]; then
    hostname "$RUN_TAG" 2>/dev/null || true
else
    sudo hostname "$RUN_TAG" 2>/dev/null || true
fi
if [ "$(hostname 2>/dev/null)" != "$RUN_TAG" ]; then
    echo "⚠️  The hostname is '$(hostname 2>/dev/null)', not '$RUN_TAG'."
    echo "   Locks this run takes will not name it, so a lock left behind by a cancellation"
    echo "   is not released by the next run and has to be released by hand."
fi

# ------------------------------------------------------------------------------
# PREFLIGHT: the tools this script and the scripts it sources call, checked
# before any state is touched.
#
# GitHub's hosted image ships every one of them, so there this never fires. It
# is for a runner the customer's repository names, whose image is someone
# else's choice: without it, a missing tool surfaced in the middle of a state,
# after `terraform init` had taken the lock, as a bare "command not found".
# `terraform` is left out on a traffic run, which never calls it -- the workflow
# skips the Terraform setup for that action.
# ------------------------------------------------------------------------------
_missing_tools=()
for _tool in jq aws git curl node gh stdbuf gzip base64 sha256sum; do
    command -v "$_tool" >/dev/null 2>&1 || _missing_tools+=("$_tool")
done
_preflight_action="apply"
if command -v jq >/dev/null 2>&1 && [ -f "${MANIFEST_PATH_INPUT:-}" ]; then
    _preflight_action=$(jq -r '.action // "apply"' "$MANIFEST_PATH_INPUT" 2>/dev/null || echo "apply")
fi
if [ "$_preflight_action" != "traffic" ] && ! command -v terraform >/dev/null 2>&1; then
    _missing_tools+=("terraform")
fi
if [ ${#_missing_tools[@]} -gt 0 ]; then
    echo "❌ This runner lacks: ${_missing_tools[*]}"
    echo "   The engine calls them, and no state was touched. Use an image that ships them."
    exit 1
fi
unset _tool _missing_tools _preflight_action

ENGINE_PATH=$(readlink -f .struct8-engine)
AUTH_SCRIPTS="$ENGINE_PATH/scripts/auth"

if [ ! -d "$AUTH_SCRIPTS" ]; then
    echo "❌ Critical error: scripts/auth folder not found"
    exit 1
fi

chmod +x $AUTH_SCRIPTS/*.sh
source "$AUTH_SCRIPTS/aws.sh"
# Here, and not only when a Google state signs in: the bucket that holds the
# states can be in Cloud Storage. See `authenticate_backend`.
source "$AUTH_SCRIPTS/google.sh"
# Credencial efêmera de escrita no R2. Sourced, e não só presente na pasta:
# `cloudflare.sh` define auth_cloudflare() e ninguém o carrega -- a
# autenticação da Cloudflare que ROLA de verdade é o bloco inline mais abaixo.
# Editar aquele arquivo achando que ele participa do fluxo não muda nada.
source "$AUTH_SCRIPTS/r2.sh"

# ==============================================================================
# FUNÇÃO DE LOG DE DEBUG
# ==============================================================================
debug_auth_status() {
    local context=$1
    echo "🔎 [DEBUG] Checking identity ($context):"
    if [ -n "$AWS_PROFILE" ]; then echo "   - AWS_PROFILE: $AWS_PROFILE"; else echo "   - AWS_PROFILE: (unset)"; fi
    if [ -n "$AWS_REGION" ]; then echo "   - AWS_REGION: $AWS_REGION"; else echo "   - AWS_REGION: (unset)"; fi

    # Verifica identidade real (se tiver credenciais carregadas)
    aws sts get-caller-identity --query "Arn" --output text 2>/dev/null || echo "   - (no active credentials in this shell)"
    echo "---------------------------------------------------"
}

# ==============================================================================
# >>> HELPER: espelha a saída de um comando no console EM TEMPO REAL e num
# arquivo (o arquivo serve SÓ pro grep de "Error acquiring the state lock"
# logo abaixo — não serve pra recuperar log pós-cancelamento: o tee grava no
# arquivo em block-buffer, então num SIGKILL o arquivo tem MENOS conteúdo do
# que o console já mostrou).
#
# NÃO envolver isto em `script`/PTY. Testado e REPROVADO: o `script` insere
# um processo a mais entre o terraform e o stdout do step, e o stdout dele
# (pipe, não-TTY) é block-buffered (~4-8KB) — o `-f` só dá flush no arquivo
# de transcript, não nesse stdout. Resultado: o log só aparecia no FINAL.
#
# O caminho abaixo é o que funciona: terraform é Go e escreve em stdout SEM
# buffer (write() direto), o pipe não segura nada, e o único buffer real é o
# do tee — que o `stdbuf -oL` já deixa line-buffered. Os heartbeats de
# progresso ("Still creating... [10s elapsed]") o terraform emite mesmo sem
# TTY, então não se perde liveness aqui.
#
# O arquivo fica no diretório do próprio state (./.struct8-live.log), então
# é naturalmente isolado por path — seguro no modo parallel_execution.
# Retorna o exit code REAL do comando (não o do tee).
# ==============================================================================
_stream_cmd() {
    local logfile="./.struct8-live.log"
    : > "$logfile"   # zera o log deste comando

    # ORDEM IMPORTA: o tee grava o arquivo CRU (sem carimbo) — o grep de lock
    # casa em '^\s*ID:'/'^\s*Who:' e um prefixo quebraria. O carimbo é só no
    # console. printf BUILTIN do bash (não awk: o mawk do Ubuntu pode não ter
    # strftime, e se ele morresse a saída sumiria inteira).
    "$@" 2>&1 \
        | stdbuf -oL tee "$logfile" \
        | while IFS= read -r _line; do printf '%(%H:%M:%S)T | %s\n' -1 "$_line"; done
    return ${PIPESTATUS[0]}
}

# ==============================================================================
# >>> NOVO — FUNÇÃO: backstop verificado (camada 4).
# Só entra em ação se o terraform falhar por lock ativo. NUNCA destrava por
# idade/estimativa de tempo — só se a API do GitHub confirmar que a run dona
# do lock já terminou (fato, não chute). Se não conseguir identificar/confirmar
# a run dona, não mexe em nada e falha normalmente, igual ao comportamento atual.
# A saída ao vivo (console + arquivo) é feita pelo _stream_cmd acima.
# ==============================================================================
run_tf_with_stale_lock_recovery() {
    local status=0 lock_id who_str owner_run_id run_status
    local logfile="./.struct8-live.log"

    # `|| status=$?`, e não `_stream_cmd` solto seguido de `status=$?`: com o
    # `set -eo pipefail` da linha 27, um comando que falha fora de uma condição
    # derruba o shell NA HORA. A linha do `status=$?` nunca chegava a rodar com
    # valor diferente de zero, e portanto TODO o resto desta função -- a
    # recuperação de lock travado inteira -- era código inalcançável. Medido num
    # shell isolado com esta mesma estrutura (função -> pipeline -> `return
    # ${PIPESTATUS[0]}` -> subshell), não deduzido: com o comando falhando, nada
    # abaixo dele imprime; com o comando passando, tudo imprime.
    _stream_cmd "$@" || status=$?

    if [ $status -ne 0 ] && grep -q "Error acquiring the state lock" "$logfile"; then
        lock_id=$(grep -oP '^\s*ID:\s+\K\S+'  "$logfile" | head -n1)
        who_str=$(grep -oP '^\s*Who:\s+\K.*' "$logfile" | head -n1)
        owner_run_id=$(echo "$who_str" | grep -oP 'gh-\K[0-9]+')

        if [ -z "$owner_run_id" ]; then
            echo "🔒 Lock is active and its owner is not an Actions run (likely a manual apply). Leaving it alone -- failing."
            return $status
        fi

        echo "🔎 Lock belongs to run #$owner_run_id. Checking its real status via the API..."
        run_status=$(gh run view "$owner_run_id" --json status --jq '.status' 2>/dev/null)

        if [ "$run_status" == "completed" ]; then
            echo "♻️  Run #$owner_run_id has finished (confirmed via the API). Forcing unlock and retrying..."
            terraform force-unlock -force "$lock_id"
            status=0
            _stream_cmd "$@" || status=$?
        else
            echo "⏳ Run #$owner_run_id is still '$run_status' -- the lock is real and active. Leaving it alone."
        fi
    fi

    return $status
}

# ==============================================================================
# `terraform apply`, run once more when every error it printed is transient.
#
# WHY. On 2026-11-19 a state failed because Cloudflare answered "404 Not Found"
# to the read the provider sends right after creating a Workers custom domain,
# and the same code applied cleanly on the next run. Until then the way out was
# the person noticing the failure and pushing again.
#
# WHAT DECIDES. scripts/apply-retry.mjs reads the error diagnostics in the log
# of the attempt, and says yes only when each of them carries an HTTP status
# from its list (404, 429, 500, 502, 503, 504) or one of its network errors.
# Why each status is in or out is written there.
#
# WHY A SECOND APPLY IS SAFE. The apply takes no saved plan: it plans again
# from the state, so what the first attempt created and recorded is not created
# again, and only what is missing is applied. The risk left is the one of a
# person applying again by hand -- a resource the cloud made without Terraform
# ever receiving its id -- and the retry adds nothing to it.
#
# NOTHING IS HIDDEN. Each retry is printed in the log, raised as a warning on
# the run's summary page, and kept in APPLY_RETRY_NOTE, which goes into the
# published apply_result.json. A state that passes on the second attempt still
# says what failed on the first: a 404 can also come from a dependency missing
# in the code, and a silent retry would cover that up.
#
# The log of the last attempt stays in ./.struct8-live.log, so a retry that
# fails too publishes ITS error.
# ==============================================================================
APPLY_RETRY_CLASSIFIER="$ENGINE_PATH/scripts/apply-retry.mjs"
APPLY_RETRY_MAX=1
APPLY_RETRY_WAIT_SECONDS=30

apply_with_transient_retry() {
    local label="$1" status=0 retries=0 verdict annotation
    APPLY_RETRY_NOTE=""

    run_tf_with_stale_lock_recovery terraform apply -auto-approve -input=false || status=$?

    while [ $status -ne 0 ] && [ $retries -lt $APPLY_RETRY_MAX ]; do
        # Condition context on purpose: under `set -e` a classifier that says no
        # (exit 1), or a missing node, would end the subshell right here.
        if ! verdict=$(node "$APPLY_RETRY_CLASSIFIER" ./.struct8-live.log 2>&1); then
            echo -e "${YELLOW}ℹ️ ${label} Not retrying the apply: ${verdict}${NC}"
            break
        fi
        retries=$((retries + 1))
        APPLY_RETRY_NOTE="${APPLY_RETRY_NOTE:+$APPLY_RETRY_NOTE; }attempt ${retries}: ${verdict}"
        echo -e "${YELLOW}🔁 ${label} The apply failed with a transient error: ${verdict}. Running it again in ${APPLY_RETRY_WAIT_SECONDS}s (retry ${retries} of ${APPLY_RETRY_MAX}).${NC}"
        # `%` is escaped because the runner reads %25, %0D and %0A as escapes.
        annotation="${label} ${verdict}"
        echo "::warning title=Apply retried after a transient error::${annotation//%/%25}"
        sleep "$APPLY_RETRY_WAIT_SECONDS"
        status=0
        run_tf_with_stale_lock_recovery terraform apply -auto-approve -input=false || status=$?
    done

    if [ $status -eq 0 ] && [ $retries -gt 0 ]; then
        echo -e "${GREEN}✅ ${label} The apply passed on retry ${retries}.${NC}"
    fi
    return $status
}

# ==============================================================================
# Lets a removed block run the command it left in the state, before the apply.
#
# WHY. Some resources need a step their provider does not take when it deletes
# them, and the generators write that step as a destroy-time `local-exec` of a
# `terraform_data` beside the resource. Terraform drops a destroy-time
# provisioner together with its block, so removing the component from the
# diagram and applying deleted the resource without the step: on 2026-11-30 the
# apply of an OCI identity domain stopped with 412 on DeleteDomain, because OCI
# deletes only an inactive domain. Terraform 1.7 has `removed` blocks, and 1.9
# provisioners inside them; this engine runs 1.5.7.
#
# WHAT IT DOES. Only when the state holds a `struct8_on_delete` field, it plans
# without refresh, reads the plan as JSON, and asks
# scripts/removed-resource-commands.mjs which removed blocks qualify. That
# script writes $REMOVED_RESOURCE_FILE, which declares each of them again with
# `count = 0` and a destroy-time provisioner that runs the command kept in the
# state. Terraform then deletes the block as a destroy would, in the order of
# the state: after what depends on it, before what it depends on. The contract
# with the generators, and what qualifies, are written in that script.
#
# WHAT IT DOES NOT DO. It never stops the apply: when the plan, its JSON or the
# script fails, it prints why and the apply runs as it did before this step.
# It runs no command itself, and it runs on apply only: a plan shows the same
# deletes without the file, and a destroy is not covered.
#
# The file starts with no dot because Terraform skips such files, and it is
# removed after the apply, whatever its outcome.
# ==============================================================================
REMOVED_RESOURCE_COMMANDS="$ENGINE_PATH/scripts/removed-resource-commands.mjs"
REMOVED_RESOURCE_FILE="struct8_engine_removed_resources.tf"

write_removed_resource_commands() {
    local label="$1" work status=0 verdict
    rm -f "./$REMOVED_RESOURCE_FILE"

    # A file, and not `state pull | grep -q`: grep stops reading at the first
    # match, and under pipefail the write that then fails turns the test false.
    work="$(mktemp -d)" || return 0
    terraform state pull > "$work/state.json" 2>/dev/null || true
    if ! grep -q '"struct8_on_delete"' "$work/state.json" 2>/dev/null; then
        rm -rf "$work"
        return 0
    fi

    echo -e "${YELLOW}🔎 ${label} The state holds commands for removed blocks. Planning without refresh to find the blocks this apply deletes...${NC}"
    # -lock=false: a read of the state, and the apply takes the lock right after.
    terraform plan -input=false -refresh=false -lock=false -out="$work/removed.tfplan" > "$work/plan.log" 2>&1 || status=$?
    if [ $status -eq 0 ]; then
        terraform show -json "$work/removed.tfplan" > "$work/removed.json" 2>> "$work/plan.log" || status=$?
    fi
    if [ $status -ne 0 ]; then
        echo -e "${YELLOW}⚠️ ${label} The plan for removed blocks failed, and the apply runs without their commands. Last lines:${NC}"
        tail -n 20 "$work/plan.log" || true
        rm -rf "$work"
        return 0
    fi

    if ! verdict=$(node "$REMOVED_RESOURCE_COMMANDS" "$work/removed.json" "./$REMOVED_RESOURCE_FILE" 2>&1); then
        rm -f "./$REMOVED_RESOURCE_FILE"
        echo -e "${YELLOW}⚠️ ${label} The apply runs without the commands of removed blocks: ${verdict}${NC}"
    elif [ -n "$verdict" ]; then
        echo "$verdict"
    fi
    rm -rf "$work"
    return 0
}

# ==============================================================================
# Hands a file to the workflow's publish step.
#
# WHY THIS INDIRECTION EXISTS
#
# The workflow uploads whatever lands in this directory, without knowing what any
# of it is. That matters because `engine.yml` is ONE file shared by every channel
# and every customer, while this script is checked out per channel -- so anything
# encoded in the workflow can only change for everyone at once. Publishing a new
# kind of file later is a change here, in the channel being developed, and never
# a change there.
#
# WHY THE NAME CARRIES THE FOLDER
#
# The archive cannot: upload-artifact roots it at the common ancestor of what it
# matched, which for a single state IS that state's folder -- so the folder name,
# the only thing saying WHICH state a file belongs to, would be gone. Encoding it
# in the filename puts it somewhere the archive cannot drop. The reader rebuilds
# the same name; see `artifact_entry_name` in AgentV2.
# ==============================================================================
publish_engine_artifact() {
    local src_dir="$1" file="$2"
    local out="${RUNNER_TEMP:-/tmp}/struct8-artifacts"

    local flat="${src_dir#./}"
    flat="${flat%/}"
    # A state at the repository root has no folder to name it after; `_root`
    # keeps the name well-formed instead of producing a leading dot.
    if [ -z "$flat" ] || [ "$flat" = "." ]; then
        flat="_root"
    else
        flat="${flat//\//__}"
    fi

    mkdir -p "$out"
    cp "$file" "$out/${flat}.${file}"
}

# ==============================================================================
# Publica o MOTIVO de um plan que não produziu resultado.
#
# POR QUE O ARQUIVO DE FALHA TEM O MESMO NOME DO DE SUCESSO
#
# Quem lê (`get_plan_result_from_artifact`, no AgentV2) procura a entrada
# `<pasta>.plan_result.json.gz` e, não encontrando, VOLTA até 5 artefatos e
# devolve a primeira que encontrar. Uma execução que falha sem publicar nada não
# produz "ainda não há resultado" no diagrama: produz o plano da execução
# ANTERIOR, entregue como se fosse a resposta de agora. Publicar a falha sob o
# mesmo nome é o que interrompe essa varredura. Um nome novo não interromperia --
# deixaria o sucesso velho no caminho e ainda exigiria mudança no leitor.
#
# O QUE VAI NA MENSAGEM, E O QUE NÃO VAI
#
# Só o bloco de erro do próprio Terraform (a caixa que começa em `╷`), limitado a
# 60 linhas; sem caixa nenhuma, as últimas 40 linhas do log. O log INTEIRO fica
# de fora de propósito: este arquivo é legível por quem lê as Actions do
# repositório, e o log carrega tudo o que o comando imprimiu antes de falhar.
# Isso reduz a exposição, não a elimina -- o bloco de erro pode citar valor de
# atributo, porque é o Terraform que escolhe o que mostrar ali.
#
# A execução continua falhando como antes. Este arquivo não é um jeito de a falha
# passar: é o que conta ao diagrama que ela aconteceu.
# ==============================================================================
#
# UM CORPO, TRÊS AÇÕES. O texto acima descreve a regra do nome, e ela vale
# igual para `apply` e `destroy`: cada ação tem o SEU arquivo, e dentro dele
# sucesso e falha dividem o nome, porque é isso que interrompe a varredura.
# Nomes separados POR AÇÃO existem pelo motivo inverso -- sem eles, o erro de um
# apply seria servido como resposta ao próximo plan.
_publish_failure_file() {
    local src_dir="$1" stage="$2" logfile="$3" outfile="$4"
    local message=""

    if [ -n "$logfile" ] && [ -f "$logfile" ]; then
        # Da primeira marca de erro até o fim. `head -n`, e não `head -c`: cortar
        # por byte parte caractere UTF-8 no meio, e o que sobra não é texto.
        message=$(awk '/^╷/ || /Error:/ { found = 1 } found' "$logfile" | head -n 60)
        if [ -z "$message" ]; then
            message=$(tail -n 40 "$logfile")
        fi
    fi

    # Os mesmos campos que o front-end já lê no arquivo de sucesso, com os dois
    # arrays vazios -- sem eles o explicador avisa "o plano não tem
    # resource_changes", que é verdade e não é a informação. `timestamp` é a hora
    # da FALHA: é dela que sai a tarja de idade, e é o que distingue esta leitura
    # de um plano velho.
    if jq -n \
        --arg stage "$stage" \
        --arg message "$message" \
        --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
            timestamp:        $ts,
            cloudman_error:   { stage: $stage, message: $message, run_url: $run_url },
            resource_changes: [],
            resource_drift:   []
        }' > "$outfile" && gzip -9 -f "$outfile"; then
        publish_engine_artifact "$src_dir" "${outfile}.gz"
        echo -e "${YELLOW}📄 [${src_dir}] ${outfile}.gz published with the failure reason (stage: ${stage}).${NC}"
    else
        # Dentro de um `if` de propósito: uma falha AQUI não pode derrubar o
        # shell, senão o passo que só avisava passaria a interromper a execução.
        echo -e "${RED}❌ [${src_dir}] Could not write the failure file ${outfile}.${NC}"
    fi

    rm -f "$outfile" "${outfile}.gz"
}

publish_plan_failure() {
    _publish_failure_file "$1" "$2" "$3" plan_result.json
    # An import of the state's code waits for its own file, and everything that
    # stops the plan stops it. `action` is run_terraform_process's, or
    # publish_state_refusal's.
    if [ "${action:-}" == "code_import" ]; then
        publish_code_plan_failure "$1" "$2" "$3"
    fi
}

# The file of a `code_import` run; see publish_code_plans.
publish_code_plan_failure() {
    _publish_failure_file "$1" "$2" "$3" code_plan.json
}

# Nome próprio, e não o do plan: o leitor de plan volta até 5 artefatos, e um
# erro de apply sob aquele nome seria servido como resposta ao próximo Plan.
publish_apply_failure() {
    _publish_failure_file "$1" "$2" "$3" apply_result.json
}

# Idem, e separado do apply porque são desfechos diferentes da mesma pasta: sob
# um nome só, a falha de um destroy responderia pelo apply anterior.
publish_destroy_failure() {
    _publish_failure_file "$1" "$2" "$3" destroy_result.json
}

# A removal from the state has its own file for the same reason: under the
# destroy's name, a removal that failed would answer for the last destroy.
publish_state_rm_failure() {
    _publish_failure_file "$1" "$2" "$3" state_rm_result.json
}

# ==============================================================================
# THE STATE HAS TO LIVE IN THE BACKEND.
#
# `terraform init -backend-config=...` over code with no `backend` block does
# not fail. Terraform prints "Missing backend configuration" as a WARNING, falls
# back to a local state in the runner's folder and carries on -- and the runner,
# with that state, is discarded when the run ends. Measured on 2026-10-12
# (952133486861/wordpress-loadtest): an apply created every resource into a
# state nobody kept, the next apply stopped on "already exists" for each one,
# and two destroys started from an empty state, reported success and deleted
# nothing.
#
# The app writes the block when its compile finds the backend bucket, and it
# refuses to send a plan or an apply whose code has none. A destroy sends no
# code: it runs the main.tf already in the repository, which may have been
# pushed before that refusal existed. Hence this check, before init, for every
# action that runs Terraform.
#
# Prints the remote backends declared in the folder's `.tf` files, one per
# line. `local` is left out: it is the same state on the runner, written down.
# ==============================================================================
remote_backend_names() {
    { grep -hoE '^[[:space:]]*backend[[:space:]]+"[A-Za-z0-9_]+"[[:space:]]*\{' -- *.tf 2>/dev/null || true; } \
        | sed -E 's/^[[:space:]]*backend[[:space:]]+"([A-Za-z0-9_]+)".*/\1/' \
        | { grep -vx 'local' || true; }
}

# ==============================================================================
# THE ACTIONS THAT RUN WITH NO BACKEND AT ALL.
#
# Scan and traffic never run init. The import draft does -- `read`, which the
# account scan sends, and `import`, the Import tab's name for the same pass --
# but it writes no state: it is a `terraform plan -generate-config-out` over
# the import blocks, and the state is written by the apply that comes after,
# from the state's own folder. The account scan's draft folder,
# `_import/<key>/`, holds only `imports.tf`, with no backend block on purpose.
#
# Measured on 2026-10-29: the backend-block check above refused that folder
# ("no backend block in this state's Terraform code"), and every account-scan
# import stopped at the read pass from 2026-10-12, when the check went in, with
# nothing in the account touched. A draft whose folder DOES declare a backend
# (the Import tab writes its header into the state's folder) still runs with it.
#
# Returns 0 when the action runs with no backend. Run from the state's folder.
# ==============================================================================
runs_without_backend() {
    case "$1" in
        scan|scan_cluster|compare_chart|traffic) return 0 ;;
        read|import)  [ -z "$(remote_backend_names)" ] ;;
        *)            return 1 ;;
    esac
}

# Publishes a refusal that stops a state before Terraform runs, through the file
# the app reads for the state's action. Same mapping as the backend-block check
# in run_terraform_process.
publish_state_refusal() {
    local path="$1" action="$2" logfile="$3"
    case "$action" in
        plan|drift|code_import) publish_plan_failure "$path" init "$logfile" ;;
        apply)      publish_apply_failure "$path" apply "$logfile" ;;
        destroy)    publish_destroy_failure "$path" destroy "$logfile" ;;
        state_rm)   publish_state_rm_failure "$path" state_rm "$logfile" ;;
    esac
}

# ==============================================================================
# WHAT INIT HANDS THE BACKEND, BY THE BACKEND THE CODE DECLARES.
#
# The s3 backend reads the AWS profile `backend`, written by auth_aws before any
# state runs. The gcs backend reads the credential file auth_google wrote for the
# state bucket, passed as `credentials`: without it the backend signs in with
# the Application Default Credentials, which are the state's own project once
# the target is signed in, and `credentials` comes first in its order.
#
# The backend has to be the GitOps Workspace's. Handed the other backend's
# arguments, init stops on `An argument named "profile" is not expected here`,
# which does not name the cause; the refusal below does.
#
# Run from the state's folder. Sets BACKEND_INIT_ARGS, or prints the refusal,
# starting at an `Error:` line, and returns 1.
# ==============================================================================
backend_init_args() {
    local backend workspace_provider="${BACKEND_PROVIDER:-aws}" cred_file
    local code_label workspace_label

    backend=$(remote_backend_names | sed -n 1p)
    BACKEND_INIT_ARGS=()

    case "${backend}:${workspace_provider}" in
        s3:aws)
            BACKEND_INIT_ARGS=(-backend-config="profile=backend" -backend-config="region=$BACKEND_REGION")
            return 0
            ;;
        gcs:google)
            cred_file=$(google_credential_file backend)
            if [ -f "$cred_file" ]; then
                BACKEND_INIT_ARGS=(-backend-config="credentials=$cred_file")
                return 0
            fi
            # authenticate_backend writes down why it has no file.
            if [ -s "${cred_file%.json}.error" ]; then
                cat "${cred_file%.json}.error"
            else
                echo "Error: no Google Cloud sign-in for the bucket that holds the states"
                echo ""
                echo "The run did not sign in to Cloud Storage before this state."
            fi
            echo "Nothing ran."
            return 1
            ;;
        s3:*|gcs:*)
            case "$backend" in
                s3)  code_label="Amazon S3" ;;
                gcs) code_label="Cloud Storage" ;;
            esac
            case "$workspace_provider" in
                aws)    workspace_label="Amazon S3" ;;
                google) workspace_label="Cloud Storage" ;;
                *)      workspace_label="'${workspace_provider}'" ;;
            esac
            echo "Error: the state's backend does not match the GitOps Workspace"
            echo ""
            echo "This state's Terraform code keeps its state in ${code_label} (backend \"${backend}\"),"
            echo "and the GitOps Workspace keeps its states in ${workspace_label}. Nothing ran."
            echo "Compile the state again and run it again."
            return 1
            ;;
        *)
            echo "Error: the engine cannot open the backend \"${backend}\""
            echo ""
            echo "This state's Terraform code keeps its state in a backend \"${backend}\". The engine"
            echo "opens states in Amazon S3 (backend \"s3\") and in Cloud Storage (backend \"gcs\")."
            echo "Nothing ran."
            return 1
            ;;
    esac
}

# ==============================================================================
# SIGNS IN TO THE BUCKET THAT HOLDS THE STATES, once per run, before any state.
#
# The cloud is the GitOps Workspace's: `backend_global_config.provider` in the
# manifest, and AWS when the manifest has no such field, which was the only
# kind there was. Signing in to AWS whatever the workspace held made a customer
# with only Google Cloud need an AWS account.
#
# A Google failure does not stop the run here. It is written down beside the
# credential file, and each state refuses in `backend_init_args` with the
# reason, through the file the app reads for its action. Stopping here would
# reach only the Actions log.
# ==============================================================================
authenticate_backend() {
    local backend_json="$1" cred_file
    case "$BACKEND_PROVIDER" in
        aws)
            # Cria o profile [backend] em ~/.aws/credentials
            auth_aws "{\"role_arn\": \"$BACKEND_ROLE\", \"region\": \"$BACKEND_REGION\"}" "backend"
            debug_auth_status "BACKEND PROFILE CRIADO"
            ;;
        google)
            cred_file=$(google_credential_file backend)
            rm -f "${cred_file%.json}.error"
            if ! auth_google "$backend_json" backend; then
                rm -f "$cred_file"
                mkdir -p "$(dirname "$cred_file")"
                printf '%s\n' "$AUTH_FAILURE_MESSAGE" > "${cred_file%.json}.error"
                printf "${RED}❌ %s${NC}\n" "$AUTH_FAILURE_MESSAGE"
            fi
            ;;
        *)
            printf "${YELLOW}⚠️  The GitOps Workspace keeps its states in '%s', which this engine does not sign in to.${NC}\n" "$BACKEND_PROVIDER"
            ;;
    esac
}

# ==============================================================================
# DESFECHO DE SUCESSO
#
# Até aqui só a falha era publicada, e só a do plan. Quem lê do lado do produto
# ficava sem duas coisas que o ciclo precisa: os ids do que o apply criou (é
# deles que sai o bloco `import` do teste de importação) e a confirmação de que
# um destroy terminou.
#
# LISTA BRANCA, NÃO REDAÇÃO. `terraform show -json` NÃO mascara valor sensível --
# está dito no comentário do plan, mais abaixo. O state depois de um apply é pior
# que um plano: carrega todo atributo de todo recurso. Em vez de redigir e torcer
# para o filtro não ter furo, aqui só quatro campos saem: endereço, tipo, nome e
# id. É o que a importação precisa, e não há o que vazar no que não é copiado.
#
# Se o jq falhar, NADA é publicado -- mesma regra do plan.
#
# `retried_after` (fourth argument, optional): what the attempts before the last
# one failed with, from apply_with_transient_retry. Present only when the apply
# was retried. It holds the classifier's one line -- HTTP status and resource
# address -- and never the error body, which can quote attribute values.
_publish_state_manifest() {
    local src_dir="$1" action="$2" outfile="$3" retried_after="${4:-}"

    if ! terraform show -json > cloudman.state.raw.json 2>/dev/null; then
        echo -e "${YELLOW}⚠️ [${src_dir}] Could not read the state; no ${outfile} published.${NC}"
        rm -f cloudman.state.raw.json
        return 0
    fi

    # Recursivo de propósito: recurso dentro de módulo é recurso, e o teste de
    # importação precisa do endereço completo dele.
    if jq \
        --arg action "$action" \
        --arg retried_after "$retried_after" \
        --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        'def walk_modules: (.resources // [])[] , ((.child_modules // [])[] | walk_modules);
         {
            timestamp: $ts,
            cloudman_result: ({ action: $action, outcome: "succeeded", run_url: $run_url }
                              + (if $retried_after == "" then {} else { retried_after: $retried_after } end)),
            resources: [ (.values.root_module // {}) | walk_modules
                         | { address, type, name, id: (.values.id // null) } ]
         }' cloudman.state.raw.json > "$outfile" && gzip -9 -f "$outfile"; then
        publish_engine_artifact "$src_dir" "${outfile}.gz"
        echo -e "${GREEN}📄 [${src_dir}] ${outfile}.gz published (identities only).${NC}"
    else
        echo -e "${RED}❌ [${src_dir}] Could not build ${outfile}; refusing to publish it.${NC}"
    fi

    rm -f cloudman.state.raw.json "$outfile" "${outfile}.gz"
}

# O que um destroy bem-sucedido deixa para trás, e o que ele achava que ia levar.
#
# POR QUE OS ENDEREÇOS VÊM DE ANTES. Depois de um destroy o state está vazio, e
# `terraform show -json` não diz mais o que existia. A lista é tirada ANTES de
# destruir, e é o que a varredura por tag confere depois -- não é prova de que
# sumiu, é a lista contra a qual perguntar.
#
# POR QUE A LIMPEZA ENTRA AQUI. Os três comandos que apagam o objeto de state no
# S3 e os dois locks no DynamoDB terminavam em `|| echo "⚠️ Warning"`: qualquer um
# podia falhar, a mensagem ia para o log e o run terminava com sucesso. Numa
# rotina que cria e destrói o dia inteiro isso acumula state e lock órfãos sem
# nada reportar. Agora o desfecho de cada um sai no arquivo.
_publish_destroy_result() {
    local src_dir="$1" addresses_file="$2" cleanup_status="$3" cleanup_detail="$4"

    # Vazio e ilegível caem no mesmo `[]`. Passar o conteúdo cru para
    # `--argjson` faria o jq abortar, e o desfecho inteiro deixaria de ser
    # publicado por causa da lista -- que é a parte dispensável dele.
    local addresses="[]"
    if [ -s "$addresses_file" ] && jq -e . "$addresses_file" >/dev/null 2>&1; then
        addresses=$(cat "$addresses_file")
    fi

    if jq -n \
        --argjson addresses "$addresses" \
        --arg cleanup "$cleanup_status" \
        --arg detail "$cleanup_detail" \
        --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
            timestamp: $ts,
            cloudman_result: { action: "destroy", outcome: "succeeded", run_url: $run_url },
            backend_cleanup: { status: $cleanup, detail: $detail },
            resources: $addresses
        }' > destroy_result.json && gzip -9 -f destroy_result.json; then
        publish_engine_artifact "$src_dir" destroy_result.json.gz
        echo -e "${GREEN}📄 [${src_dir}] destroy_result.json.gz published (backend cleanup: ${cleanup_status}).${NC}"
    else
        echo -e "${RED}❌ [${src_dir}] Could not build destroy_result.json; refusing to publish it.${NC}"
    fi

    rm -f destroy_result.json destroy_result.json.gz
}

STATE_ENTRIES="$ENGINE_PATH/scripts/state-entries.mjs"
STATE_MOVE="$ENGINE_PATH/scripts/state-move.mjs"

# What a readonly init prints when the provider set or its versions changed in
# the workspace, the only failures `init -upgrade` is run again for. A checksum
# mismatch is not one of them: see DEPENDENCY LOCK in run_terraform_process.
PROVIDER_SET_CHANGED="does not match configured version constraint|Inconsistent dependency lock file|required by this configuration but no version is selected|Provider dependency changes detected"

# ==============================================================================
# THE PROVIDER CONFIGURATIONS THE STATE STILL USES, FOR THE APP.
#
# Terraform refuses to plan, apply or destroy a managed resource whose aliased
# provider configuration is gone from the code: "Provider configuration not
# present" (measured with Terraform 1.5.7 on 2026-11-15). The block goes away
# when the last resource of another account leaves the diagram, while the
# resource is still in the state, so the run that should destroy it stops. The
# app keeps that block in the code for as long as the state uses it, and this
# is how it learns what the state uses: each state writes the list here when it
# ends, and report_state_progress sends it with the report that closes the
# state.
#
# Only the source, the alias, a count and the addresses leave the state
# (`state-entries.mjs providers`). The state itself stays in memory, as in
# remove_from_state.
#
# Only the actions that read the remote state write the list, and only after
# init: a plan, a drift check, an apply, a destroy and a removal from the state.
# A failed read writes nothing, so the app keeps the list of the last run
# instead of reading an empty one. Never fails the run.
# ==============================================================================
STATE_PROVIDERS_DIR="${RUNNER_TEMP:-/tmp}/struct8-state-providers"

# The same flattening as publish_engine_artifact, so two states never share a
# file.
state_providers_file() {
    local flat="${1#./}"
    flat="${flat%/}"
    if [ -z "$flat" ] || [ "$flat" = "." ]; then
        flat="_root"
    else
        flat="${flat//\//__}"
    fi
    printf '%s/%s.json' "$STATE_PROVIDERS_DIR" "$flat"
}

# Runs inside the state's folder: from the EXIT trap of the state's subshell,
# and from the destroy, before it removes the local cache.
record_state_providers() {
    local path="$1" action="$2" file="" tmp="" state_json=""

    case "$action" in
        plan|drift|code_import|apply|destroy|state_rm) ;;
        *) return 0 ;;
    esac
    [ -d .terraform ] || return 0
    mkdir -p "$STATE_PROVIDERS_DIR" 2>/dev/null || return 0

    file=$(state_providers_file "$path")
    tmp="${file}.tmp"
    if ! state_json=$(terraform state pull 2>/dev/null); then
        return 0
    fi
    if printf '%s' "$state_json" | node "$STATE_ENTRIES" providers > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        mv -f "$tmp" "$file" || true
    else
        rm -f "$tmp"
    fi
    return 0
}

# ==============================================================================
# A PROVIDER THE STATE STILL USES, AND THE MANIFEST BRINGS NO CREDENTIAL FOR.
#
# A state can hold resources of a provider its code no longer declares. The case
# that brought this in is 952133486861/CDNMain, on 2026-10-22: an AWS state whose
# CloudFront distribution had written a CNAME in a Cloudflare zone. The
# connection left the diagram, the compile stopped sending the Cloudflare
# credential (`additional_auth`), and the record stayed in the state. Terraform
# still has to reach that record -- to refresh it on a plan, and to delete it on
# the apply that drops it or on a destroy -- so it started the Cloudflare
# provider with an empty configuration, and Cloudflare refused the call: error
# 9106, "Missing X-Auth-Key, X-Auth-Email or Authorization headers". Two applies
# and two destroys failed that way within an hour, and nothing in the diagram
# could put the credential back.
#
# A resource the code does not declare is reached through the provider's DEFAULT
# configuration, which the Cloudflare provider reads from CLOUDFLARE_API_TOKEN.
# Exporting the token is enough for the run to go on as if the manifest had
# brought it: the record is refreshed, and deleted by the apply or the destroy
# that drops it.
#
# WHICH TOKEN. The account comes from the state itself -- `account_id`, or
# `account.id` on a zone -- and the secret is AUTH_CLOUDFLARE_<account>, the name
# the app writes. A state that names no account uses the repository's
# Cloudflare secret when there is exactly one. Anything else is left alone, with
# a warning naming the resources: the run then fails the way it did before, and
# a token picked at random would be the wrong fix.
#
# WHAT IT DOES NOT COVER: a resource under an aliased configuration (the AWS
# account of another state, `provider "aws" { alias = ... }`). Terraform refuses
# to run without that block in the code, whatever credential is around. Such a
# resource leaves the state through `state_rm`, below.
#
# Runs inside the state's folder, after init and after the manifest's own
# credentials. Never fails the run: what it cannot settle, Terraform reports.
# ==============================================================================
sign_in_providers_left_in_state() {
    local label="$1" use="" accounts=() secret="" token="" candidates="" count=0

    # Already signed in, through the state's own provider or `additional_auth`.
    [ -n "${CLOUDFLARE_API_TOKEN:-}" ] && return 0
    # Init installs every provider the state names, not only the ones the code
    # declares, and records each in the lock file. Without Cloudflare there,
    # there is nothing to look for, and the state is not read.
    grep -qs 'registry.terraform.io/cloudflare/cloudflare' .terraform.lock.hcl || return 0

    use=$(terraform state pull 2>/dev/null \
        | node "$STATE_ENTRIES" provider-use registry.terraform.io/cloudflare/cloudflare 2>/dev/null) || use=""
    [ -z "$use" ] && return 0

    echo -e "${YELLOW}🔎 ${label} The state holds Cloudflare resources, and the manifest brings no Cloudflare credential:${NC}"
    printf '%s\n' "$use" | sed -n '2,$p' | sed 's/^/   - /'

    read -r -a accounts <<< "$(printf '%s\n' "$use" | sed -n '1p')"
    if [ ${#accounts[@]} -eq 1 ]; then
        secret="AUTH_CLOUDFLARE_${accounts[0]^^}"
    elif [ ${#accounts[@]} -eq 0 ]; then
        candidates=$(echo "$SECRETS_CONTEXT" \
            | jq -r 'keys[] | select(ascii_upcase | startswith("AUTH_CLOUDFLARE_"))' 2>/dev/null) || candidates=""
        count=$(printf '%s' "$candidates" | grep -c . || true)
        if [ "$count" -eq 1 ]; then
            secret="$candidates"
        fi
    fi

    if [ -z "$secret" ]; then
        if [ ${#accounts[@]} -gt 1 ]; then
            echo "⚠️  ${label} They belong to ${#accounts[@]} Cloudflare accounts (${accounts[*]}), and one token signs in to one. No credential was added."
        else
            echo "⚠️  ${label} The state names no Cloudflare account, and the repository does not hold exactly one AUTH_CLOUDFLARE_ secret. No credential was added."
        fi
        return 0
    fi

    # Matched without regard to case: the secret names the account in capitals,
    # and the state writes it in lowercase.
    token=$(echo "$SECRETS_CONTEXT" \
        | jq -r --arg key "$secret" \
            'first(to_entries[] | select((.key | ascii_upcase) == ($key | ascii_upcase)) | .value) // empty' \
        2>/dev/null) || token=""
    if [ -z "$token" ] || [ "$token" == "null" ]; then
        echo "⚠️  ${label} The repository has no secret ${secret}. No credential was added."
        return 0
    fi

    export CLOUDFLARE_API_TOKEN="$token"
    echo "🔑 ${label} Signed in to Cloudflare with ${secret}, so Terraform can reach them."
}

# ==============================================================================
# THE FOLDER THAT HOLDS THE CREDENTIALS OF THE STATES.
#
# Under RUNNER_TEMP, which GitHub empties at the start and at the end of every
# job, and readable by the runner's user only. Each state gets a folder of its
# own inside it (`mktemp -d`), so two states running at the same time never
# write the same file.
# ==============================================================================
credential_root() {
    local root="${RUNNER_TEMP:-/tmp}/struct8-cred"
    mkdir -p "$root" && chmod 700 "$root" && printf '%s' "$root"
}

# ==============================================================================
# THE STATE'S OWN COPY OF THE AWS CLI FILES.
#
# auth_aws writes the state's account into the profile `target` of
# ~/.aws/credentials, and the states of a stage run at the same time. Two AWS
# states of different accounts wrote the same profile, and the one that wrote
# last decided the account of both: the provider block names the profile, not
# the account, so nothing stopped a plan or an apply in the other account.
#
# Each state now works on a copy of ~/.aws/credentials and ~/.aws/config, taken
# after authenticate_backend wrote the profile `backend`, so the s3 backend
# still finds it. AWS_SHARED_CREDENTIALS_FILE and AWS_CONFIG_FILE point the AWS
# CLI, Terraform's AWS provider and the s3 backend at the copy, and
# `aws configure set`, which auth_aws calls, writes into it.
#
# Called inside the state's subshell, so the two variables end with it. The
# sign-in by `credentials` entries writes its files into the state's folder the
# same way, through the deliveries the app declares, and does not call this.
# ==============================================================================
isolate_aws_profiles() {
    local root dir
    local credentials="${AWS_SHARED_CREDENTIALS_FILE:-$HOME/.aws/credentials}"
    local config="${AWS_CONFIG_FILE:-$HOME/.aws/config}"
    root=$(credential_root) || return 1
    dir=$(mktemp -d "$root/aws.XXXXXX") || return 1
    chmod 700 "$dir"
    : > "$dir/credentials"
    : > "$dir/config"
    chmod 600 "$dir/credentials" "$dir/config"
    if [ -f "$credentials" ]; then cat "$credentials" > "$dir/credentials"; fi
    if [ -f "$config" ]; then cat "$config" > "$dir/config"; fi
    export AWS_SHARED_CREDENTIALS_FILE="$dir/credentials"
    export AWS_CONFIG_FILE="$dir/config"
}

# ==============================================================================
# THE SIGN-IN OF A STATE THAT BRINGS `credentials` ENTRIES.
#
# The manifest lists one entry per account the state uses, the state's own among
# them: the sign-in method (a GitHub secret, or this job's OIDC token traded with
# AWS, Google Cloud or Azure) and where the result goes (environment variables,
# an INI section, a file). scripts/credentials/sign-in.mjs signs in to each and
# writes env.sh, which this function sources. The entries replace the Cloudflare
# lookup, the `additional_auth` loop and auth_${provider} of
# run_terraform_process; a manifest without them signs in the way it did before.
#
# The secrets go to Node on stdin. SECRETS_CONTEXT is kept out of the
# environment of every child process, and an environment variable would reach
# the `aws` and `az` the sign-in starts.
#
# A refusal goes to the file the app reads for the state's action, with the
# reason sign-in.mjs wrote: a method or delivery this engine does not have, two
# entries that write the same variable, a sign-in a cloud refused.
#
# Called inside the state's subshell, from the state's folder.
# ==============================================================================
sign_in_credentials() {
    local path="$1" action="$2" credentials_json="$3" label="$4"
    local root state_dir status=0

    root=$(credential_root) || return 1
    state_dir=$(mktemp -d "$root/state.XXXXXX") || return 1
    chmod 700 "$state_dir"
    printf '%s' "$credentials_json" > "$state_dir/credentials.json"

    echo -e "${CYAN}🔑 ${label} Signing in to the accounts this state uses...${NC}"
    printf '%s' "$SECRETS_CONTEXT" \
        | node "$ENGINE_PATH/scripts/credentials/sign-in.mjs" "$state_dir/credentials.json" "$state_dir" "$root" \
        || status=$?

    if [ $status -ne 0 ]; then
        {
            if [ -s "$state_dir/failure.txt" ]; then
                cat "$state_dir/failure.txt"
            else
                echo "Error: could not sign in to the accounts of this state"
                echo ""
                echo "The sign-in ended with status ${status}."
            fi
            echo "No resource was changed."
        } | tee ./.struct8-live.log
        publish_state_refusal "$path" "$action" "./.struct8-live.log"
        return 1
    fi

    # shellcheck source=/dev/null
    source "$state_dir/env.sh"
}

# ==============================================================================
# The version of the state object in the bucket, or nothing.
#
# Taken before and after a removal and published with it. The bucket keeps the
# previous version (S3 with versioning, Cloud Storage with object versioning),
# and this is the number that brings it back. Best effort: a bucket without
# versioning answers nothing, and the removal does not wait on it.
#
# Runs inside the state's folder, after init.
# ==============================================================================
state_object_version() {
    local backend_file=".terraform/terraform.tfstate" backend="" bucket="" key="" cred="" token="" work="" code="" version=""

    [ -f "$backend_file" ] || return 0
    backend=$(jq -r '.backend.type // empty' "$backend_file" 2>/dev/null) || backend=""

    case "$backend" in
        s3)
            bucket=$(jq -r '.backend.config.bucket // empty' "$backend_file" 2>/dev/null) || bucket=""
            bucket="${bucket:-$BACKEND_BUCKET}"
            key=$(jq -r '.backend.config.key // empty' "$backend_file" 2>/dev/null) || key=""
            if [ -n "$bucket" ] && [ -n "$key" ]; then
                version=$(aws s3api head-object --bucket "$bucket" --key "$key" \
                    --profile backend --region "$BACKEND_REGION" \
                    --query VersionId --output text 2>/dev/null) || version=""
            fi
            ;;
        gcs)
            bucket=$(jq -r '.backend.config.bucket // empty' "$backend_file" 2>/dev/null) || bucket=""
            key=$(gcs_object_name "$(jq -r '.backend.config.prefix // empty' "$backend_file" 2>/dev/null)" tfstate)
            cred=$(jq -r '.backend.config.credentials // empty' "$backend_file" 2>/dev/null) || cred=""
            cred="${cred:-$(google_credential_file backend)}"
            if [ -n "$bucket" ] && token=$(google_access_token "$cred" 2>/dev/null) && work=$(mktemp -d); then
                code=$(_google_api GET "$(gcs_object_url "$bucket" "$key")" "$work/meta" "$token")
                if [ "$code" == "200" ]; then
                    version=$(jq -r '.generation // empty' "$work/meta" 2>/dev/null) || version=""
                fi
                rm -rf "$work"
            fi
            ;;
    esac

    # What the AWS CLI prints for an object in a bucket without versioning.
    case "$version" in None|null) version="" ;; esac
    printf '%s' "$version"
}

# What a removal from the state did: the instances it took, the serial and the
# object version of the state on each side, and what the state holds now.
#
# Read from files node wrote -- identities only, never attribute values -- and
# by `--slurpfile` rather than `--argjson`: what a state holds can run past the
# size of a command line.
_publish_state_rm_result() {
    local src_dir="$1" removed_file="$2" after_file="$3" version_before="$4" version_after="$5"

    # An unreadable file becomes `{}`, and the fields read from it become null.
    # The removal already happened; losing its record over the list of what is
    # left would be the worse outcome.
    local f
    for f in "$removed_file" "$after_file"; do
        if ! [ -s "$f" ] || ! jq -e . "$f" >/dev/null 2>&1; then
            echo '{}' > "$f"
        fi
    done

    if jq -n \
        --slurpfile removed "$removed_file" \
        --slurpfile after "$after_file" \
        --arg version_before "$version_before" \
        --arg version_after "$version_after" \
        --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '($removed[0]) as $r | ($after[0]) as $a |
         {
            timestamp: $ts,
            cloudman_result: { action: "state_rm", outcome: "succeeded", run_url: $run_url },
            removed: ($r.matched // []),
            state_before: {
                serial: $r.serial, lineage: $r.lineage,
                object_version: (if $version_before == "" then null else $version_before end)
            },
            state_after: {
                serial: $a.serial, lineage: $a.lineage,
                object_version: (if $version_after == "" then null else $version_after end)
            },
            resources: ($a.resources // null)
         }' > state_rm_result.json && gzip -9 -f state_rm_result.json; then
        publish_engine_artifact "$src_dir" state_rm_result.json.gz
        echo -e "${GREEN}📄 [${src_dir}] state_rm_result.json.gz published.${NC}"
    else
        echo -e "${RED}❌ [${src_dir}] Could not build state_rm_result.json; refusing to publish it.${NC}"
    fi

    rm -f state_rm_result.json state_rm_result.json.gz
}

# Prints the lines given, one per argument, to the console and to the log the
# failure file reads, and publishes the refusal. The first line has to start
# with `Error:`: that is where the failure file begins reading.
_refuse_state_rm() {
    local path="$1" stage="$2"
    shift 2
    printf '%s\n' "$@" | tee ./.struct8-live.log
    publish_state_rm_failure "$path" "$stage" "./.struct8-live.log"
}

# ==============================================================================
# REMOVES RESOURCES FROM A STATE, AND NOTHING FROM THE CLOUD.
#
# `terraform state rm`, for what Terraform cannot get past on its own: a
# resource the state holds that no run can reach any more. Struct8 runs
# Terraform only on this runner, so until this action the only way out was
# someone with the backend's credentials running the command by hand. Nor can
# the code ask for it: the `removed` block is Terraform 1.7, and the engine runs
# 1.5.7.
#
# What it guarantees:
#   - Every address has to name something in the state, or nothing is removed.
#     The refusal lists the ones that named nothing.
#   - It does not sign in to the state's cloud. `state rm` reads and writes the
#     state and calls no provider, and this action is for the runs where a
#     provider is what fails.
#   - It takes the state lock, through the recovery the other actions use.
#   - The version of the state object before and after goes out with the
#     result, so a removal made by mistake can be undone from the bucket.
#
# The resource is NOT deleted in the cloud. Struct8 stops managing it, and if
# the code still declares it, the next apply tries to create it again.
#
# Runs inside the state's folder, after init. `requested` holds the addresses,
# one per line. With `move_json` (the manifest's `state_rm.move_to`), the
# resources go to another state instead: see `move_to_state`.
# ==============================================================================
# Whether the manifest's `state_rm.move_to`, as the stage loop passes it, asks
# for a move: anything but empty or `null`.
is_state_move() {
    [ -n "${1:-}" ] && [ "$1" != "null" ]
}

remove_from_state() {
    local path="$1" requested="$2" label="$3" move_json="${4:-}" repo_root="${5:-}"
    local requests=() line="" state_json="" gone="" status=0
    local version_before="" version_after=""
    local removed_file="cloudman.state_rm.removed.json" after_file="cloudman.state_rm.after.json"

    if is_state_move "$move_json"; then
        move_to_state "$path" "$requested" "$label" "$move_json" "$repo_root"
        return $?
    fi

    while IFS= read -r line; do
        if [ -n "$line" ]; then requests+=("$line"); fi
    done <<< "$requested"

    if [ ${#requests[@]} -eq 0 ]; then
        _refuse_state_rm "$path" request \
            "Error: no resource named to remove from the state" \
            "" \
            "The request to remove resources from the state of ${path} names none. Nothing changed."
        return 1
    fi

    # One read of the state for both questions. It stays in this shell and
    # reaches node on stdin; it is never written to disk.
    if ! state_json=$(terraform state pull 2>./.struct8-live.log); then
        cat ./.struct8-live.log
        publish_state_rm_failure "$path" read "./.struct8-live.log"
        return 1
    fi

    if ! gone=$(printf '%s' "$state_json" | node "$STATE_ENTRIES" missing "${requests[@]}") \
        || ! printf '%s' "$state_json" | node "$STATE_ENTRIES" resolve "${requests[@]}" > "$removed_file"; then
        state_json=""
        rm -f "$removed_file"
        _refuse_state_rm "$path" read \
            "Error: the state of ${path} could not be listed" \
            "" \
            "The engine read the state and could not list what it holds. Nothing changed."
        return 1
    fi
    state_json=""

    if [ -n "$gone" ]; then
        rm -f "$removed_file"
        local gone_lines=()
        while IFS= read -r line; do
            if [ -n "$line" ]; then gone_lines+=("  - ${line}"); fi
        done <<< "$gone"
        _refuse_state_rm "$path" request \
            "Error: the state of ${path} does not hold every resource named" \
            "" \
            "Not in the state:" \
            "${gone_lines[@]}" \
            "" \
            "Nothing was removed, the other resources named included."
        return 1
    fi

    echo "🗑️  ${label} Removing from the state; the resources stay in the cloud:"
    printf '   - %s\n' "${requests[@]}"

    version_before=$(state_object_version)

    # `--` ends the options: an address never reaches Terraform as a flag.
    run_tf_with_stale_lock_recovery terraform state rm -lock=true -- "${requests[@]}" || status=$?
    if [ $status -ne 0 ]; then
        echo "❌ ${label} terraform state rm failed."
        publish_state_rm_failure "$path" state_rm "./.struct8-live.log"
        rm -f "$removed_file"
        return $status
    fi

    version_after=$(state_object_version)

    if ! terraform state pull 2>/dev/null | node "$STATE_ENTRIES" list > "$after_file"; then
        rm -f "$after_file"
    fi

    _publish_state_rm_result "$path" "$removed_file" "$after_file" "$version_before" "$version_after"
    rm -f "$removed_file" "$after_file"
    echo -e "${GREEN}✅ ${label} Removed from the state.${NC}"
}

# ==============================================================================
# MOVES RESOURCES FROM THIS STATE TO ANOTHER ONE, AND NOTHING IN THE CLOUD.
#
# `state_rm` with `move_to`: the resources leave this state and enter the state
# of another folder of the same repository, with every attribute they had. No
# provider is called and nothing is imported, so it works the same for every
# cloud. The provider-specific part of moving by removal and import -- the id
# each resource type is imported by -- does not exist here.
#
# HOW. Terraform 1.5.7 has no command that moves between two backends. It has
# `terraform state mv -state=<file> -state-out=<file>`, which moves between two
# state FILES. So the engine pulls both states, moves on the files, and pushes
# both back. Measured with 1.5.7 on 2026-12-03: after the two pushes, the plan
# of each state, with the resource declared in the destination's code and gone
# from the source's, has no changes.
#
# THE CHECK, BEFORE ANY WRITE. The push that starts the move carries the code
# of both states as it will be after the move. Before writing either state,
# the engine plans each folder's code over its moved state file
# (`_plan_moved_state`) and reads the plans (`state-move.mjs verdict`). A
# resource either plan would create, delete or replace stops the move, and the
# refusal names it, its state and the change: a resource left behind in the
# source, a reference the move broke, or an attribute that depends on the
# state the resource is in. Changes in place, a tag for instance, go on and
# are listed in the result. Drift that has nothing to do with the move stops it
# too: the check cannot tell it from a change the move causes. The plans read
# the cloud, which is why a move signs in before it runs (PASSO 2).
#
# THE SOURCE IS WRITTEN FIRST. Between the two pushes the resource is either in
# no state (source written first) or in both (destination first). In no state,
# nothing deletes it. In both, the next apply of the source, whose code no
# longer declares it, deletes it in the cloud. When the destination cannot be
# written, the source gets its state back.
#
# WHAT GUARDS AGAINST A RUN IN BETWEEN. `terraform state push` refuses a state
# whose serial is below the backend's, or the same serial with other content
# (measured with 1.5.7, same day). Each `state mv` adds one to the serial of
# both files, so after k moves they stand k above their backends, and a write
# in between at any serial up to k-1 above would be overwritten: both files
# are pushed exactly one above the serial read, and any write in between makes
# the push refuse. (The push checks the file's serial and writes the one after
# it.) And before the first push both states are read again and
# compared with what was moved: a state written in between stops the move with
# nothing written.
#
# A PUSH THAT FAILS IS READ AGAIN. A push can report an error after the backend
# took the file: the S3 backend writes the object, then the digest in DynamoDB.
# Putting the source back after a destination push that went through would
# leave the resources in both states, and the next apply of the one whose code
# does not declare them would delete them in the cloud. So after a failed push
# the engine reads that state again: what it sent (the same lineage, outputs
# and resources; the serial cannot tell) means the push went through; the
# state it read before means it did not; anything else, and the engine writes
# nothing more and says where the resources are. The source is put back only
# over what the move wrote, never over a write of another run.
#
# The destination must not be another state of the same run: the two would
# run Terraform in the same folder at the same time.
#
# A `from` the source state does not hold is skipped, and the result names it:
# the app sends every address the moved components have in the source's code,
# and one that was never applied has nothing to move. A `to` the destination
# already holds stops the whole move.
#
# The state files stay on the runner for the length of the move, in a folder
# only the runner's user reads, under RUNNER_TEMP, and are deleted when it ends.
# GitHub empties RUNNER_TEMP at the start and end of every job, so a run
# cancelled halfway does not leave them on a self-hosted runner either. They
# hold attribute values, secrets included, as the state in the bucket does.
#
# Runs inside the source state's folder, after its init. `repo_root` is the
# folder the state paths of the manifest start from.
# ==============================================================================
move_to_state() {
    local path="$1" requested="$2" label="$3" move_json="$4" repo_root="$5"
    local spec="" dest="" dest_dir="" line="" from="" to="" status=0 work=""
    local root_real="" dest_real="" other=""
    local requests=() froms=() tos=()

    if ! spec=$(node "$STATE_MOVE" spec "$move_json" 2>&1); then
        _refuse_state_rm "$path" request "$spec" "" "Nothing changed."
        return 1
    fi
    dest=$(printf '%s\n' "$spec" | sed -n 1p)
    while IFS=$'\t' read -r from to; do
        if [ -n "$from" ]; then froms+=("$from"); tos+=("$to"); fi
    done <<< "$(printf '%s\n' "$spec" | sed -n '2,$p')"

    # A move names its resources in `move_to.moves` only, and `state_rm.addresses`
    # stays empty. An engine from before the move ignores `move_to` and refuses an
    # empty list, so it never runs a move as a plain removal, which would leave
    # the resources in no state.
    while IFS= read -r line; do
        if [ -n "$line" ]; then requests+=("$line"); fi
    done <<< "$requested"
    if [ ${#requests[@]} -gt 0 ]; then
        _refuse_state_rm "$path" request \
            "Error: a move to another state also names resources to remove" \
            "" \
            "The request moves resources from ${path} to ${dest} and also names resources to remove from ${path}." \
            "A move names its resources in the move only. Nothing changed."
        return 1
    fi

    dest_dir="${repo_root%/}/${dest}"
    # Inside the repository once every symlink is followed: state-move.mjs
    # refuses `..` and absolute paths in the text, and this refuses a folder
    # of the repository that leads out of it.
    if [ -n "$repo_root" ] && [ -d "$dest_dir" ]; then
        root_real=$(cd "$repo_root" && pwd -P)
        dest_real=$(cd "$dest_dir" && pwd -P)
        case "$dest_real/" in
            "$root_real"/*) ;;
            *)
                _refuse_state_rm "$path" request \
                    "Error: the destination of the move is outside the repository" \
                    "" \
                    "The folder ${dest} leads outside the repository of the states. Nothing changed."
                return 1
                ;;
        esac
        while IFS= read -r other; do
            if [ -n "$other" ] && [ -d "${repo_root%/}/${other}" ] \
                && [ "$(cd "${repo_root%/}/${other}" && pwd -P)" == "$dest_real" ] \
                && [ "$dest_real" != "$(pwd -P)" ]; then
                _refuse_state_rm "$path" request \
                    "Error: the destination of the move is another state of this run" \
                    "" \
                    "This run also runs the state of ${dest}, and the two would use its folder at the same time." \
                    "Move the resources in a run of their own. Nothing changed."
                return 1
            fi
        done <<< "$(jq -r '.pipeline_stages[]?.states[]?.path // empty' "${MANIFEST_PATH:-/dev/null}" 2>/dev/null || true)"
    fi
    if [ -z "$repo_root" ] || [ ! -d "$dest_dir" ] || [ -z "$(cd "$dest_dir" && remote_backend_names)" ]; then
        _refuse_state_rm "$path" destination \
            "Error: the engine cannot open the destination state ${dest}" \
            "" \
            "The repository has no Terraform code with a backend block for ${dest}, so its state cannot be" \
            "opened. Compile the destination state and run a plan, which sends its code to the repository," \
            "then move the resources again. Nothing changed."
        return 1
    fi
    if [ "$(cd "$dest_dir" && pwd -P)" == "$(pwd -P)" ]; then
        _refuse_state_rm "$path" request \
            "Error: the destination of the move is the state the resources are in" \
            "" \
            "Both sides of the move are ${path}. Nothing changed."
        return 1
    fi

    if ! work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/struct8-move.XXXXXX"); then
        _refuse_state_rm "$path" read \
            "Error: the engine could not make a working folder for the move" \
            "" \
            "Nothing changed."
        return 1
    fi
    chmod 700 "$work"
    _move_to_state_steps || status=$?
    rm -rf "$work"
    rm -f "$dest_dir/.struct8-live.log"
    return $status
}

# Prints each argument on a line of its own; nothing for no arguments.
_move_lines() {
    local item
    for item in "$@"; do printf '%s\n' "$item"; done
}

# Reads the state of the folder it runs in into `file`, and prints its head
# (`<serial> <lineage>`, or `empty`), or `unreadable`.
_pull_head() {
    local file="$1"

    if terraform state pull > "$file" 2>/dev/null && node "$STATE_MOVE" head < "$file" 2>/dev/null; then
        return 0
    fi
    echo "unreadable"
}

# Gives the state file `file` the serial one above the one in `head`
# (`<serial> <lineage>`, as `state-move.mjs head` prints it), with nothing
# else in it changed.
_set_moved_serial() {
    local file="$1" head="$2" serial=""

    serial=${head%% *}
    case "$serial" in ''|*[!0-9]*) return 1 ;; esac
    node "$STATE_MOVE" reserial "$((serial + 1))" < "$file" > "$file.serial" || { rm -f "$file.serial"; return 1; }
    mv -f "$file.serial" "$file"
}

# Inits the state of the folder it runs in, from its own backend block, and
# writes what the state holds to `out`. Runs in a subshell, inside the
# destination's folder: BACKEND_INIT_ARGS and the folder change stay there.
#
# The dependency lock is put back byte for byte, and one that did not exist is
# removed: the move starts no provider, so whatever init selected is not a
# selection to record in the repository.
_open_state_for_move() {
    local out="$1" lock_copy="" status=0

    if ! backend_init_args; then return 1; fi

    if [ -f .terraform.lock.hcl ]; then
        lock_copy=$(mktemp) && cp .terraform.lock.hcl "$lock_copy"
        terraform init -reconfigure -input=false -lockfile=readonly "${BACKEND_INIT_ARGS[@]}" \
            > "$work/destination.init.log" 2>&1 || status=$?
        cat "$work/destination.init.log"
        if [ $status -ne 0 ] && grep -qE "$PROVIDER_SET_CHANGED" "$work/destination.init.log"; then
            status=0
            terraform init -reconfigure -input=false -upgrade "${BACKEND_INIT_ARGS[@]}" || status=$?
        fi
        if [ -n "$lock_copy" ]; then cp "$lock_copy" .terraform.lock.hcl; rm -f "$lock_copy"; fi
    else
        terraform init -reconfigure -input=false "${BACKEND_INIT_ARGS[@]}" || status=$?
        rm -f .terraform.lock.hcl
    fi
    if [ $status -ne 0 ]; then return $status; fi

    terraform state pull > "$out"
}

# Puts the source state back as it was before the move, after its push went
# through and the destination's did not. Only over the file the move wrote: a
# state another run wrote since then is not the move's to replace, and the
# resources stay in no state, which deletes nothing. The serial has to be above
# the one in the backend, or `terraform state push` refuses it. Runs in the
# source's folder.
_put_source_back() {
    local current="" serial=""

    current=$(_pull_head "$work/source.now.tfstate")
    if [ "$current" == "unreadable" ] \
        || ! node "$STATE_MOVE" same "$work/source.tfstate" < "$work/source.now.tfstate" 2>/dev/null; then
        echo "The state of ${path} changed after the move wrote it, or could not be read; the engine does not write over it."
        return 1
    fi
    serial=${current%% *}
    case "$serial" in ''|*[!0-9]*) return 1 ;; esac
    node "$STATE_MOVE" reserial "$((serial + 1))" < "$work/source.before.tfstate" > "$work/source.back.tfstate" \
        || return 1
    run_tf_with_stale_lock_recovery terraform state push -lock=true -- "$work/source.back.tfstate"
}

# Plans the code of `folder` over the state file `state`: the plan's JSON goes
# to $work/<name>.plan.json and its output to $work/<name>.plan.log.
#
# Neither the folder nor its backend is touched. The plan runs in a copy of
# the folder made beside it, at the same depth, so that a relative path in the
# code (`${path.module}/../src`) leads where it leads from the folder. The
# copy's backend is replaced by a local one that reads a copy of `state`
# (`state-move.mjs backend`). Providers go to a cache of the move's own, in
# `work`: the second plan reuses what the first downloaded, and no cache of the
# runner is written. The copy is deleted whatever the plan returns.
_plan_moved_state() {
    local folder="$1" state="$2" name="$3" copy="" entry="" status=0

    copy=$(mktemp -d "$(dirname "$folder")/.struct8-move-check.XXXXXX") || return 1
    for entry in "$folder"/* "$folder"/.[!.]*; do
        [ -e "$entry" ] || continue
        case "$(basename "$entry")" in
            .terraform|.struct8-*) continue ;;
        esac
        cp -R "$entry" "$copy/" || status=$?
    done
    cp "$state" "$work/$name.check.tfstate" || status=$?
    node "$STATE_MOVE" backend "$work/$name.check.tfstate" > "$copy/struct8_move_check_override.tf.json" || status=$?
    if [ $status -eq 0 ]; then
        (
            cd "$copy" || exit 1
            export TF_PLUGIN_CACHE_DIR="$work/plugins"
            terraform init -input=false -reconfigure \
                && terraform plan -input=false -lock=false -out="$work/$name.tfplan" \
                && terraform show -json "$work/$name.tfplan" > "$work/$name.plan.json"
        ) > "$work/$name.plan.log" 2>&1 || status=$?
    fi
    rm -rf "$copy"
    return $status
}

# Whether `address`, from a plan, is or is inside one of the addresses after
# the first argument: a module call moves whole, and its resources are planned
# as `module.x.<type>.<name>`.
_address_under() {
    local address="$1" item
    shift
    for item in "$@"; do
        case "$address" in
            "$item"|"$item".*|"$item"\[*) return 0 ;;
        esac
    done
    return 1
}

# The check of a move, before any write: see the header of `move_to_state`.
# Reads and sets the variables of `_move_to_state_steps`, and writes the
# changes in place to $work/updates.json. Returns 1 when the move stops, with
# the refusal published.
_check_moved_states() {
    local side="" folder="" name="" verdict="" change="" address="" words=""
    local refusals=() updates=()

    mkdir -p "$work/plugins"
    # The run links the external repositories it cloned (`.external_modules`)
    # into the folder of each state it runs, and a move runs from the source's
    # folder only. The destination's code reads them through the same relative
    # path, a Lambda's source among them, so its folder gets the link too.
    if [ -e .external_modules ] && [ ! -e "$dest_dir/.external_modules" ]; then
        ln -sfn "$(readlink -f .external_modules)" "$dest_dir/.external_modules"
    fi
    echo "🔎 ${label} Planning ${path} and ${dest} with the code sent with the move, over the states as the move leaves them..."
    for side in source destination; do
        if [ "$side" == "source" ]; then
            folder=$(pwd -P)
            name="$path"
        else
            folder=$(cd "$dest_dir" && pwd -P)
            name="$dest"
        fi
        if ! _plan_moved_state "$folder" "$work/$side.tfstate" "$side"; then
            cat "$work/$side.plan.log" 2>/dev/null || true
            {
                echo "Error: the plan of ${name} over the moved state failed"
                echo ""
                awk '/^╷/ || /Error:/ { found = 1 } found' "$work/$side.plan.log" 2>/dev/null | head -n 40
                echo ""
                echo "The engine checks a move with the plan of both states. Nothing was written to either state."
            } > "$log"
            publish_state_rm_failure "$path" check "$log"
            return 1
        fi
        cat "$work/$side.plan.log"
        if ! verdict=$(node "$STATE_MOVE" verdict "$work/$side.plan.json" 2>&1); then
            _refuse_state_rm "$path" check "$verdict" "" "Nothing was written to either state."
            return 1
        fi
        while IFS=$'\t' read -r change address; do
            [ -n "$address" ] || continue
            # A resource that was never applied moves in the code only: the
            # destination creates it, as the source would have.
            if [ "$side" == "destination" ] && [ "$change" == "create" ] \
                && [ ${#skipped_to[@]} -gt 0 ] && _address_under "$address" "${skipped_to[@]}"; then
                continue
            fi
            case "$change" in
                update)  updates+=("${name}"$'\t'"${address}"); continue ;;
                create)  words="would be created" ;;
                delete)  words="would be deleted" ;;
                replace) words="would be replaced: deleted and created again" ;;
                *)       words="would change (${change})" ;;
            esac
            refusals+=("  - ${address} ${words}, in the state of ${name}")
        done <<< "$verdict"
    done

    if [ ${#refusals[@]} -gt 0 ]; then
        _refuse_state_rm "$path" check \
            "Error: the move would change resources in the cloud" \
            "" \
            "The plans of ${path} and ${dest}, with the code sent with the move and the states as the move leaves them:" \
            "${refusals[@]}" \
            "" \
            "Nothing was written to either state."
        return 1
    fi

    _move_lines "${updates[@]}" | node "$STATE_MOVE" pairs > "$work/updates.json" 2>/dev/null \
        || echo '[]' > "$work/updates.json"
    if [ ${#updates[@]} -gt 0 ]; then
        echo "ℹ️  ${label} The plans change these resources in place, and the move goes on:"
        printf '   - %s\n' "${updates[@]//$'\t'/: }"
    fi
    return 0
}

# The steps of `move_to_state`, which owns the variables and deletes `work`
# whatever they return.
_move_to_state_steps() {
    local i=0 gone="" free="" head_source="" head_dest="" now="" dest_now=""
    local moving_from=() moving_to=() skipped=() skipped_to=() taken=()
    local version_before="" version_after="" dest_version_before="" dest_version_after=""
    local log="./.struct8-live.log" push_error=""

    # ---- What the source state holds.
    if ! terraform state pull > "$work/source.tfstate" 2>"$log"; then
        cat "$log"
        publish_state_rm_failure "$path" read "$log"
        return 1
    fi
    cp "$work/source.tfstate" "$work/source.before.tfstate"
    if ! head_source=$(node "$STATE_MOVE" head < "$work/source.tfstate") \
        || ! gone=$(node "$STATE_ENTRIES" missing "${froms[@]}" < "$work/source.tfstate"); then
        _refuse_state_rm "$path" read \
            "Error: the state of ${path} could not be listed" \
            "" \
            "The engine read the state and could not list what it holds. Nothing changed."
        return 1
    fi
    for i in "${!froms[@]}"; do
        if printf '%s\n' "$gone" | grep -qxF -- "${froms[$i]}"; then
            skipped+=("${froms[$i]}")
            skipped_to+=("${tos[$i]}")
        else
            moving_from+=("${froms[$i]}")
            moving_to+=("${tos[$i]}")
        fi
    done

    # ---- What the destination state holds.
    echo "📦 ${label} Opening the destination state ${dest}..."
    if ! ( cd "$dest_dir" && _open_state_for_move "$work/destination.tfstate" ) > "$work/destination.log" 2>&1; then
        cat "$work/destination.log"
        cp "$work/destination.log" "$log"
        printf '\n%s\n' "The engine could not open the state of ${dest}. Nothing changed." >> "$log"
        publish_state_rm_failure "$path" destination "$log"
        return 1
    fi
    if ! head_dest=$(node "$STATE_MOVE" head < "$work/destination.tfstate"); then
        _refuse_state_rm "$path" destination \
            "Error: the state of ${dest} could not be read" \
            "" \
            "What the engine read for the destination is not a Terraform state. Nothing changed."
        return 1
    fi
    if [ "$head_dest" == "empty" ]; then
        # Never written: `state mv` makes the file, with a lineage of its own.
        rm -f "$work/destination.tfstate"
    elif [ ${#moving_to[@]} -gt 0 ]; then
        if ! free=$(node "$STATE_ENTRIES" missing "${moving_to[@]}" < "$work/destination.tfstate"); then
            _refuse_state_rm "$path" destination \
                "Error: the state of ${dest} could not be listed" \
                "" \
                "The engine read the destination state and could not list what it holds. Nothing changed."
            return 1
        fi
        for i in "${!moving_to[@]}"; do
            if ! printf '%s\n' "$free" | grep -qxF -- "${moving_to[$i]}"; then
                taken+=("  - ${moving_to[$i]}")
            fi
        done
    fi
    if [ ${#taken[@]} -gt 0 ]; then
        _refuse_state_rm "$path" request \
            "Error: the state of ${dest} already holds a resource at the address of one being moved" \
            "" \
            "Already in the state of ${dest}:" \
            "${taken[@]}" \
            "" \
            "Nothing was moved, the other resources named included."
        return 1
    fi

    if [ ${#moving_from[@]} -eq 0 ]; then
        echo "ℹ️  ${label} The state of ${path} holds none of the resources named; nothing to move."
        node "$STATE_ENTRIES" resolve < "$work/source.tfstate" > "$work/removed.json" 2>/dev/null || echo '{}' > "$work/removed.json"
        node "$STATE_ENTRIES" list < "$work/source.tfstate" > "$work/after.json" 2>/dev/null || echo '{}' > "$work/after.json"
        if [ -f "$work/destination.tfstate" ]; then
            node "$STATE_ENTRIES" list < "$work/destination.tfstate" > "$work/dest-after.json" 2>/dev/null || echo '{}' > "$work/dest-after.json"
        else
            echo '{}' > "$work/dest-after.json"
        fi
        version_before=$(state_object_version)
        dest_version_before=$(cd "$dest_dir" && state_object_version)
        _publish_state_mv_result "$version_before" "$version_before" "$head_dest" "$dest_version_before" "$dest_version_before"
        return 0
    fi

    node "$STATE_ENTRIES" resolve "${moving_from[@]}" < "$work/source.tfstate" > "$work/removed.json" 2>/dev/null \
        || echo '{}' > "$work/removed.json"

    # ---- The move, on the two files. Nothing is written to a backend yet.
    mkdir -p "$work/mv"
    : > "$log"
    for i in "${!moving_from[@]}"; do
        if ! ( cd "$work/mv" && terraform state mv -lock=false \
                -state=../source.tfstate -state-out=../destination.tfstate \
                -- "${moving_from[$i]}" "${moving_to[$i]}" ) >> "$log" 2>&1; then
            printf '\n%s\n' "Nothing was written to either state." >> "$log"
            cat "$log"
            publish_state_rm_failure "$path" move "$log"
            return 1
        fi
    done

    # ---- One serial above what each backend held: see the header. A
    # destination never written takes the serial `state mv` gave it.
    if ! _set_moved_serial "$work/source.tfstate" "$head_source" \
        || { [ "$head_dest" != "empty" ] && ! _set_moved_serial "$work/destination.tfstate" "$head_dest"; }; then
        _refuse_state_rm "$path" move \
            "Error: the engine could not set the serial of the moved states" \
            "" \
            "Nothing was written to either state."
        return 1
    fi

    # ---- The check: the plan of each state over its moved file.
    _check_moved_states || return 1

    # ---- Neither state may have changed since it was read.
    now=$(terraform state pull 2>/dev/null | node "$STATE_MOVE" head 2>/dev/null) || now="unreadable"
    dest_now=$( (cd "$dest_dir" && terraform state pull 2>/dev/null) | node "$STATE_MOVE" head 2>/dev/null) \
        || dest_now="unreadable"
    if [ "$now" != "$head_source" ] || [ "$dest_now" != "$head_dest" ]; then
        _refuse_state_rm "$path" push \
            "Error: a state changed while the move was being prepared" \
            "" \
            "The state of ${path} or of ${dest} was written after the engine read it, by another run" \
            "or by hand. Nothing was written to either state. Move the resources again."
        return 1
    fi

    version_before=$(state_object_version)
    dest_version_before=$(cd "$dest_dir" && state_object_version)

    # ---- The source first: see the header.
    echo "📤 ${label} Writing the state of ${path} without the resources moved:"
    printf '   - %s\n' "${moving_from[@]}"
    if ! run_tf_with_stale_lock_recovery terraform state push -lock=true -- "$work/source.tfstate"; then
        # Read again: the push may have gone through before it failed.
        now=$(_pull_head "$work/source.now.tfstate")
        if [ "$now" == "$head_source" ]; then
            printf '\n%s\n' "Nothing was written to either state." >> "$log"
            publish_state_rm_failure "$path" push "$log"
            return 1
        fi
        if [ "$now" == "unreadable" ] \
            || ! node "$STATE_MOVE" same "$work/source.tfstate" < "$work/source.now.tfstate" 2>/dev/null; then
            push_error=$(cat "$log" 2>/dev/null || true)
            {
                echo "Error: the state of ${path} could not be written, and the engine cannot tell whether it holds these resources"
                printf '  - %s\n' "${moving_from[@]}"
                echo "If it does not, they are in no state, which deletes nothing in the cloud. Version ${version_before:-unknown}"
                echo "of the state object of ${path} holds them. Nothing was written to the state of ${dest}."
                echo ""
                printf '%s\n' "$push_error"
            } > "$log"
            cat "$log"
            publish_state_rm_failure "$path" push "$log"
            return 1
        fi
        echo "ℹ️  ${label} The push reported an error, and the state of ${path} holds what it sent: the move goes on."
    fi

    echo "📥 ${label} Writing the state of ${dest} with them."
    if ! ( cd "$dest_dir" && run_tf_with_stale_lock_recovery terraform state push -lock=true -- "$work/destination.tfstate" ); then
        push_error=$(cat "$dest_dir/.struct8-live.log" 2>/dev/null || true)
        # Read again: a push that went through before it failed must not send
        # the resources back, or they would be in both states.
        dest_now=$(cd "$dest_dir" && _pull_head "$work/destination.now.tfstate")
        if [ "$dest_now" != "unreadable" ] && [ "$dest_now" != "$head_dest" ] \
            && node "$STATE_MOVE" same "$work/destination.tfstate" < "$work/destination.now.tfstate" 2>/dev/null; then
            echo "ℹ️  ${label} The push reported an error, and the state of ${dest} holds what it sent: the move went through."
        elif [ "$dest_now" == "$head_dest" ] && _put_source_back; then
            {
                echo "Error: the state of ${dest} could not be written"
                echo ""
                echo "The resources went back to the state of ${path}. Nothing moved."
                echo ""
                printf '%s\n' "$push_error"
            } > "$log"
            cat "$log"
            publish_state_rm_failure "$path" push "$log"
            return 1
        else
            {
                echo "Error: the state of ${dest} could not be written, and ${path} could not get its resources back"
                echo "These resources may be in no state now, which deletes nothing in the cloud:"
                printf '  - %s\n' "${moving_from[@]}"
                echo "Version ${version_before:-unknown} of the state object of ${path} holds them."
                echo ""
                printf '%s\n' "$push_error"
            } > "$log"
            cat "$log"
            publish_state_rm_failure "$path" push "$log"
            return 1
        fi
    fi

    version_after=$(state_object_version)
    dest_version_after=$(cd "$dest_dir" && state_object_version)
    terraform state pull 2>/dev/null | node "$STATE_ENTRIES" list > "$work/after.json" 2>/dev/null \
        || echo '{}' > "$work/after.json"
    (cd "$dest_dir" && terraform state pull 2>/dev/null) | node "$STATE_ENTRIES" list > "$work/dest-after.json" 2>/dev/null \
        || echo '{}' > "$work/dest-after.json"

    _publish_state_mv_result "$version_before" "$version_after" "$head_dest" "$dest_version_before" "$dest_version_after"
    echo -e "${GREEN}✅ ${label} Moved to the state of ${dest}.${NC}"
}

# The result of a move, in the removal's file: `removed` is what left the
# source, as a removal reports it, and `moved_to` says where it went. Reads the
# variables of `_move_to_state_steps` and the files it left in `work`.
_publish_state_mv_result() {
    local version_before="$1" version_after="$2" head_dest="$3" dest_version_before="$4" dest_version_after="$5"
    local dest_serial="" dest_lineage="" i=0 f

    if [ "$head_dest" != "empty" ]; then
        dest_serial=${head_dest%% *}
        dest_lineage=${head_dest#* }
    fi
    for i in "${!moving_from[@]}"; do
        printf '%s\t%s\n' "${moving_from[$i]}" "${moving_to[$i]}"
    done | node "$STATE_MOVE" pairs > "$work/moves.json" 2>/dev/null || echo '[]' > "$work/moves.json"
    _move_lines "${skipped[@]}" | node "$STATE_MOVE" lines > "$work/skipped.json" 2>/dev/null \
        || echo '[]' > "$work/skipped.json"

    for f in "$work/removed.json" "$work/after.json" "$work/dest-after.json"; do
        if ! [ -s "$f" ] || ! jq -e . "$f" >/dev/null 2>&1; then echo '{}' > "$f"; fi
    done
    for f in "$work/moves.json" "$work/skipped.json" "$work/updates.json"; do
        if ! [ -s "$f" ] || ! jq -e . "$f" >/dev/null 2>&1; then echo '[]' > "$f"; fi
    done

    if jq -n \
        --slurpfile removed "$work/removed.json" \
        --slurpfile after "$work/after.json" \
        --slurpfile dest_after "$work/dest-after.json" \
        --slurpfile moves "$work/moves.json" \
        --slurpfile skipped "$work/skipped.json" \
        --slurpfile updates "$work/updates.json" \
        --arg dest "$dest" \
        --arg version_before "$version_before" \
        --arg version_after "$version_after" \
        --arg dest_serial "$dest_serial" \
        --arg dest_lineage "$dest_lineage" \
        --arg dest_version_before "$dest_version_before" \
        --arg dest_version_after "$dest_version_after" \
        --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        'def version($v): if $v == "" then null else $v end;
         ($removed[0]) as $r | ($after[0]) as $a | ($dest_after[0]) as $d |
         {
            timestamp: $ts,
            cloudman_result: { action: "state_rm", outcome: "succeeded", run_url: $run_url },
            removed: ($r.matched // []),
            state_before: {
                serial: $r.serial, lineage: $r.lineage,
                object_version: version($version_before)
            },
            state_after: {
                serial: $a.serial, lineage: $a.lineage,
                object_version: version($version_after)
            },
            resources: ($a.resources // null),
            moved_to: {
                path: $dest,
                moves: ($moves[0] // []),
                skipped: ($skipped[0] // []),
                updates: (($updates[0] // []) | map({ state: .from, address: .to })),
                state_before: {
                    serial: (if $dest_serial == "" then null else ($dest_serial | tonumber) end),
                    lineage: version($dest_lineage),
                    object_version: version($dest_version_before)
                },
                state_after: {
                    serial: $d.serial, lineage: $d.lineage,
                    object_version: version($dest_version_after)
                },
                resources: ($d.resources // null)
            }
         }' > state_rm_result.json && gzip -9 -f state_rm_result.json; then
        publish_engine_artifact "$path" state_rm_result.json.gz
        echo -e "${GREEN}📄 [${path}] state_rm_result.json.gz published.${NC}"
    else
        echo -e "${RED}❌ [${path}] Could not build state_rm_result.json; refusing to publish it.${NC}"
    fi

    rm -f state_rm_result.json state_rm_result.json.gz
}

# ==============================================================================
# DIVISÃO BLUE/GREEN
#
# O canvas move o percentual entre as duas versões, e quem guarda esse número é
# um recurso da conta do CLIENTE: um parâmetro do SSM ou uma chave de um
# KeyValueStore do CloudFront na AWS, um par chave/valor na Cloudflare. Um
# pipeline pode ter mais de uma loja ligada, e o manifesto traz uma entrada por
# loja: cada uma passa por aqui sozinha. A escrita acontece AQUI, e não numa chamada direta do navegador,
# por uma razão só: as credenciais do cliente já estão neste runner, resolvidas
# para esta conta. Qualquer outro caminho precisaria de um segredo novo, por
# provedor, guardado e rotacionado em algum lugar.
#
# NÃO É TERRAFORM, de propósito. O recurso é criado pelo apply, com `value` em
# `ignore_changes`; o que passa por aqui é só o movimento do valor. Um apply por
# clique de percentual levaria minutos e gravaria cada ajuste no repositório.
#
# A FUSÃO ACONTECE AQUI E EM MAIS LUGAR NENHUM
#
# O documento guarda TODOS os estágios (`{"alpha": {...}, "beta": {...}}`), e
# gravar só o que mudou apagaria os outros -- um ajuste no alpha levaria junto a
# divisão do beta, calado, porque o documento resultante continua válido. Fundir
# exige o valor de HOJE, que só este runner lê: outro operador pode ter mexido
# desde que a aba do canvas abriu. Por isso o canvas manda só a parte dele.
# ==============================================================================

# Documento atual do estágio, já com a parte nova no lugar.
# Documento ausente, vazio ou ilegível vira documento novo: é a primeira escrita
# depois do apply que criou a chave, e recusar aqui travaria o primeiro canary de
# todo cliente.
_traffic_merge() {
    local current=$1 stage=$2 split=$3

    if [ -z "$current" ] || ! echo "$current" | jq empty >/dev/null 2>&1; then
        current="{}"
    fi

    echo "$current" | jq -c --arg stage "$stage" --argjson split "$split" '.[$stage] = $split'
}

_traffic_write_aws() {
    local document=$1 stage=$2 split=$3 address=$4 label=$5

    local region
    region=$(echo "$address" | jq -r '.region // empty')
    [ -z "$region" ] && region="${AWS_REGION:-us-east-1}"

    local current existed=1
    current=$(aws ssm get-parameter --name "$document" --with-decryption --region "$region" \
                  --query 'Parameter.Value' --output text 2>/dev/null) || existed=0

    local merged
    merged=$(_traffic_merge "$current" "$stage" "$split") || return 1

    # `--type` só na criação. Num parâmetro que já existe, declarar o tipo
    # converteria um SecureString em String sem ninguém pedir -- e quem decide
    # isso é o cliente no diagrama, não este script.
    if [ "$existed" -eq 1 ]; then
        aws ssm put-parameter --name "$document" --overwrite \
            --value "$merged" --region "$region" >/dev/null || return 1
    else
        echo "ℹ️  ${label} traffic: parameter '$document' not found, creating it."
        aws ssm put-parameter --name "$document" --type String \
            --value "$merged" --region "$region" >/dev/null || return 1
    fi
}

# Uma chave de um KeyValueStore do CloudFront. É o único dado que uma CloudFront
# Function lê: ela não chama o SSM nem serviço nenhum, então um roteador na borda
# só enxerga a divisão se ela estiver aqui.
#
# Toda escrita leva o ETag do store (`--if-match`), e o store recusa quando outra
# escrita entrou no meio. Aí a leitura, a fusão e a escrita recomeçam inteiras,
# porque a fusão tem de partir do valor de AGORA. O AWS CLI v2 assina essas
# chamadas com SigV4A, que o serviço exige.
_traffic_write_aws_kvs() {
    local document=$1 stage=$2 split=$3 address=$4 label=$5

    local kvs_arn
    kvs_arn=$(echo "$address" | jq -r '.key_value_store_arn // empty')
    if [ -z "$kvs_arn" ]; then
        echo "❌ ${label} traffic: the manifest carries no key_value_store_arn for the KeyValueStore key."
        return 1
    fi

    local attempt etag current merged size response
    for attempt in 1 2 3; do
        if ! etag=$(aws cloudfront-keyvaluestore describe-key-value-store --kvs-arn "$kvs_arn" \
                        --query 'ETag' --output text 2>&1); then
            echo "❌ ${label} traffic: could not read the KeyValueStore '$kvs_arn'."
            echo "$etag"
            return 1
        fi

        # Chave ausente é a primeira escrita depois do apply. Qualquer outra falha
        # para aqui: tratá-la como documento novo gravaria só este estágio e
        # apagaria a divisão dos outros.
        if ! current=$(aws cloudfront-keyvaluestore get-key --kvs-arn "$kvs_arn" --key "$document" \
                           --query 'Value' --output text 2>&1); then
            case "$current" in
                *ResourceNotFound*) current="" ;;
                *)
                    echo "❌ ${label} traffic: could not read the key '$document'."
                    echo "$current"
                    return 1
                    ;;
            esac
        fi

        merged=$(_traffic_merge "$current" "$stage" "$split") || return 1

        # Um valor cabe em 1 KB. Recusar aqui diz o tamanho; a API só diria que
        # o valor é inválido.
        size=$(printf '%s' "$merged" | wc -c | tr -d '[:space:]')
        if [ "$size" -gt 1024 ]; then
            echo "❌ ${label} traffic: the document for '$document' has ${size} bytes, and a KeyValueStore value holds at most 1024."
            return 1
        fi

        if response=$(aws cloudfront-keyvaluestore put-key --kvs-arn "$kvs_arn" --key "$document" \
                          --value "$merged" --if-match "$etag" 2>&1); then
            return 0
        fi

        echo "⚠️  ${label} traffic: the KeyValueStore refused write ${attempt} of 3."
        echo "$response"
    done

    echo "❌ ${label} traffic: the KeyValueStore refused three writes in a row."
    return 1
}

_traffic_write_cloudflare() {
    local document=$1 stage=$2 split=$3 address=$4 label=$5

    local account_id namespace_id
    account_id=$(echo "$address" | jq -r '.account_id // empty')
    namespace_id=$(echo "$address" | jq -r '.namespace_id // empty')

    if [ -z "$account_id" ] || [ -z "$namespace_id" ]; then
        echo "❌ ${label} traffic: the manifest carries no account_id/namespace_id for the KV pair."
        return 1
    fi
    if [ -z "$CLOUDFLARE_API_TOKEN" ]; then
        echo "❌ ${label} traffic: CLOUDFLARE_API_TOKEN is not set for this state."
        return 1
    fi

    local api="https://api.cloudflare.com/client/v4/accounts/${account_id}/storage/kv/namespaces/${namespace_id}/values/${document}"

    # 404 na chave é o caso normal da primeira escrita, e o corpo devolvido não é
    # o valor -- `_traffic_merge` trata isso como documento novo.
    local current
    current=$(curl -sS -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" "$api" 2>/dev/null) || current=""

    local merged
    merged=$(_traffic_merge "$current" "$stage" "$split") || return 1

    # Por arquivo, e não `-F "value=$merged"`: o valor é JSON e leva chaves,
    # aspas e vírgulas que o parser de formulário do curl interpreta.
    local body_file
    body_file=$(mktemp)
    printf '%s' "$merged" > "$body_file"

    local response rc=0
    response=$(curl -sS -X PUT -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
                    -F "value=<${body_file}" -F 'metadata={}' "$api" 2>&1) || rc=$?
    rm -f "$body_file"

    if [ $rc -ne 0 ]; then
        echo "❌ ${label} traffic: the call to the Cloudflare API failed."
        echo "$response"
        return 1
    fi

    # A API responde 200 com `"success": false` no corpo -- conferir só o código
    # de saída do curl deixaria passar token sem permissão e namespace errado.
    if [ "$(echo "$response" | jq -r '.success // false' 2>/dev/null)" != "true" ]; then
        echo "❌ ${label} traffic: Cloudflare refused the write."
        echo "$response"
        return 1
    fi
}

# Roteia por provedor. Provedor sem escrita nomeada FALHA ALTO: seguir calado
# devolveria sucesso para uma mudança de tráfego que não aconteceu, e o canvas
# passaria a mostrar um percentual que a nuvem não tem.
#
# Na AWS há dois tipos de loja, e `store_type` diz qual. Manifesto sem o campo
# vem de um canvas anterior ao KeyValueStore, e lá a loja só podia ser o
# parâmetro do SSM.
apply_traffic_split() {
    local traffic_json=$1 provider=$2 label=$3

    local document stage split address store_type
    document=$(echo "$traffic_json" | jq -r '.document // empty')
    stage=$(echo "$traffic_json" | jq -r '.stage // empty')
    split=$(echo "$traffic_json" | jq -c '.split // empty')
    address=$(echo "$traffic_json" | jq -c '.address // {}')
    store_type=$(echo "$traffic_json" | jq -r '.store_type // empty')

    if [ -z "$document" ] || [ -z "$stage" ] || [ -z "$split" ]; then
        echo "❌ ${label} traffic: the manifest entry has no document, stage or split."
        return 1
    fi

    echo "🎛️  ${label} traffic: stage '${stage}' -> ${split}"

    case "$provider" in
        aws)
            if [ "$store_type" == "aws_cloudfrontkeyvaluestore_key" ]; then
                _traffic_write_aws_kvs "$document" "$stage" "$split" "$address" "$label"
            else
                _traffic_write_aws "$document" "$stage" "$split" "$address" "$label"
            fi
            ;;
        cloudflare) _traffic_write_cloudflare "$document" "$stage" "$split" "$address" "$label" ;;
        *)
            echo "❌ ${label} traffic: provider '$provider' has no traffic store writer in this engine."
            return 1
            ;;
    esac
}

# ==============================================================================
# THE CODE OF A STATE THE CUSTOMER'S AGENT WRITES.
#
# The diagram draws such a state from its code, and the code stays in the
# repository, written by the customer's agent. Two things about it only a run
# can answer:
#
#   - what the code declares, which takes a plan: `code_import`, below;
#   - that what is about to be applied is what the diagram checked:
#     refuse_unchecked_code.
#
# Both read the state's `code` in the manifest:
#   files      { "main.tf": "<sha256>", ... }, of the code the last check accepted
#   base       the commit of that code, for a code import to plan it again
#   generated  { files: { "main.tf": "<text>", ... }, on_state }, the code Struct8
#              would write for the state, for a code import to compare with the
#              customer's (publish_code_plans)
# ==============================================================================

# An archive with nothing in it, where the code names the one an imported Lambda
# function points at. Returns 1 when there was nothing to write.
write_imported_lambda_placeholder() {
    grep -rqs "imported_lambda_placeholder.zip" --include="*.tf" . 2>/dev/null || return 1
    [ ! -f "imported_lambda_placeholder.zip" ] || return 1
    printf 'PK\005\006\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' \
        > imported_lambda_placeholder.zip
}

# Stops an apply of code the diagram did not check; see check-code-files.mjs. A
# manifest that brings no list is the push of a state Struct8 writes, or of an
# app older than the list, and is not stopped. Run from the state's folder.
refuse_unchecked_code() {
    local path="$1" action="$2" code_json="$3" label="$4" files="" status=0
    files=$(printf '%s' "$code_json" | jq -c '.files // empty' 2>/dev/null) || files=""
    [ -n "$files" ] || return 0

    printf '%s' "$files" | node "$ENGINE_PATH/scripts/check-code-files.mjs" . > ./.struct8-live.log || status=$?
    if [ $status -eq 0 ]; then
        echo "✅ ${label} The code is the one the diagram checked."
        return 0
    fi
    cat ./.struct8-live.log
    publish_state_refusal "$path" "$action" "./.struct8-live.log"
    return 1
}

# The plan of the code of one commit, from no state, written as
# `<out>` in the state's folder and published. Run from the state's folder.
#
# WHY FROM NO STATE. The diagram is drawn from this plan, and two codes are
# compared by theirs. A plan against the state changes with what was applied,
# while the code did not: the values the cloud filled in would come and go from
# the fields, and read as edits. What the code would do to the account is
# plan_result.json, of the plan just made.
#
# WHY IN A COPY. It is the commit's own tree, so a module read through `../` is
# the commit's too, and the folder of the state keeps the init it has.
#
# The override file sends Terraform to a local state, which does not exist
# yet. Terraform takes a backend of an override file in place of the code's.
#
# `generated` is the manifest's `code.generated`: the plan is of that code, in the
# place of the commit's. `state_file` is a copy of the state to plan it against,
# from which <out> says what that code would do to each resource.
_code_plan_of_commit() {
    local path="$1" commit="$2" repo_root="$3" out="$4" label="$5" generated="${6:-}" state_file="${7:-}"
    local here tree folder status=0 stage=init
    here=$(pwd)
    tree=$(mktemp -d) || return 1
    folder="$tree/$path"

    if ! git -C "$repo_root" archive "$commit" 2>"$here/.struct8-code.log" | tar -x -C "$tree" || [ ! -d "$folder" ]; then
        echo "Error: the commit ${commit} has no folder ${path}" >> "$here/.struct8-code.log"
        _publish_failure_file "$path" checkout "$here/.struct8-code.log" "$out"
        rm -rf "$tree" "$here/.struct8-code.log"
        return 1
    fi

    (
        cd "$folder" || exit 1
        if [ -n "$generated" ]; then
            echo checkout > "$tree/struct8-stage"
            printf '%s' "$generated" | node "$ENGINE_PATH/scripts/code-plan.mjs" place . "$here/.terraform.lock.hcl" \
                2>./.struct8-live.log || exit 1
            echo init > "$tree/struct8-stage"
        fi
        node "$ENGINE_PATH/scripts/code-plan.mjs" files . > "$tree/struct8-files.json" || exit 1
        if [ -e "$here/.external_modules" ]; then
            ln -sfn "$(readlink -f "$here/.external_modules")" .external_modules
        fi
        write_imported_lambda_placeholder || true
        # `terraform.tfstate` is where a local backend with no path reads the state.
        if [ -n "$state_file" ]; then
            cp "$state_file" ./terraform.tfstate || exit 1
        else
            # An import block asks about the state and the account; see removeImportBlocks.
            # The files published, read above, keep it.
            node "$ENGINE_PATH/scripts/code-plan.mjs" without-imports . 2>./.struct8-live.log || exit 1
        fi
        printf 'terraform {\n  backend "local" {}\n}\n' > struct8_no_state_override.tf
        _stream_cmd terraform init -reconfigure -input=false || exit 1
        echo plan > "$tree/struct8-stage"
        _stream_cmd terraform plan -input=false -lock=false -out=struct8.code.tfplan || exit 1
        echo show > "$tree/struct8-stage"
        terraform show -json struct8.code.tfplan > "$tree/struct8-plan.json" 2>./.struct8-live.log || exit 1
        echo redact > "$tree/struct8-stage"
        if [ -n "$state_file" ]; then
            node "$ENGINE_PATH/scripts/code-plan.mjs" on-state "$tree/struct8-plan.json" "$commit" "$tree/struct8-out.json" \
                2>./.struct8-live.log || exit 1
        else
            node "$ENGINE_PATH/scripts/code-plan.mjs" publish "$tree/struct8-plan.json" "$tree/struct8-files.json" . \
                "$commit" "$tree/struct8-out.json" 2>./.struct8-live.log || exit 1
        fi
    ) || status=$?

    if [ $status -eq 0 ] && cp "$tree/struct8-out.json" "./$out" && gzip -9 -f "./$out"; then
        publish_engine_artifact "$path" "${out}.gz"
        echo "✅ ${label} ${out}.gz ready (sensitive values removed)."
    else
        status=1
        [ ! -f "$tree/struct8-stage" ] || stage=$(cat "$tree/struct8-stage")
        _publish_failure_file "$path" "$stage" "$folder/.struct8-live.log" "$out"
    fi
    # The tree holds the plan with every value in it.
    rm -rf "$tree" "./$out" "./${out}.gz" ./.struct8-code.log
    return $status
}

# Publishes code_plan.json, of the code being imported, and
# code_plan_base.json, of the code the diagram was last checked against, when
# the manifest names its commit. A base that does not plan leaves a file that
# says why and does not fail the run: the import goes on, and a person confirms
# the code. Run from the state's folder.
#
# A manifest with `code.generated` asks for the comparison with the code Struct8
# would write, in two runs. The first publishes code_plan.json and, of the generated
# code, code_plan_generated.json. The app tells from the two which resource is which,
# and the second (`on_state`) publishes generated_plan_result.json: that code, now
# with the moved and import blocks, against a COPY of the state, so nothing locks the
# state and nothing can write to it. A generated code that does not plan is an answer
# about that code, and does not fail the run.
publish_code_plans() {
    local path="$1" code_json="$2" repo_root="$3" label="$4" commit="" base="" generated="" state_file=""
    # One key for the two plans, which is what lets their fingerprints be
    # compared, and drawn here so that nothing outside this run can try values
    # against them.
    local STRUCT8_FINGERPRINT_KEY
    STRUCT8_FINGERPRINT_KEY=$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')
    export STRUCT8_FINGERPRINT_KEY

    commit=$(git -C "$repo_root" rev-parse HEAD) || return 1
    generated=$(printf '%s' "$code_json" | jq -c '.generated // empty' 2>/dev/null) || generated=""
    if [ -n "$generated" ] && [ "$(printf '%s' "$generated" | jq -r '.on_state // empty')" == "true" ]; then
        echo "▶️ ${label} Planning the code Struct8 would write against a copy of the state..."
        state_file="$(mktemp -d)/struct8.tfstate" || return 1
        if terraform state pull > "$state_file" 2>./.struct8-live.log; then
            _code_plan_of_commit "$path" "$commit" "$repo_root" generated_plan_result.json "$label" "$generated" "$state_file" || true
        else
            _publish_failure_file "$path" show ./.struct8-live.log generated_plan_result.json
        fi
        # The state, with every value in it.
        rm -rf "$(dirname "$state_file")" ./.struct8-live.log
        return 0
    fi

    echo "▶️ ${label} Planning the code from no state..."
    _code_plan_of_commit "$path" "$commit" "$repo_root" code_plan.json "$label" || return 1
    if [ -n "$generated" ]; then
        echo "▶️ ${label} Planning the code Struct8 would write from no state..."
        _code_plan_of_commit "$path" "$commit" "$repo_root" code_plan_generated.json "$label" "$generated" || true
        return 0
    fi

    base=$(printf '%s' "$code_json" | jq -r '.base // empty' 2>/dev/null) || base=""
    [[ "$base" =~ ^[0-9a-f]{40}$ ]] || return 0
    echo "▶️ ${label} Planning the code of ${base:0:7}, the last one checked..."
    # The checkout brings two commits.
    if ! git -C "$repo_root" cat-file -e "${base}^{commit}" 2>/dev/null; then
        git -C "$repo_root" fetch -q --depth 1 origin "$base" 2>/dev/null || true
    fi
    _code_plan_of_commit "$path" "$base" "$repo_root" code_plan_base.json "$label" || true
    return 0
}

# ==============================================================================
# FUNÇÃO PRINCIPAL: Execução do Terraform
# ==============================================================================
run_terraform_process() {
    local path=$1
    local action=$2
    local auth_json=$3
    local provider=$4
    # Credenciais de nuvens ESTRANGEIRAS que este state também usa, além
    # da própria ($auth_json). Existe porque um state deixou de ser de um
    # provider só: um state AWS pode legitimamente escrever um
    # cloudflare_dns_record (domínio registrado na Cloudflare apontando
    # pra um recurso AWS), e aí o apply falha por falta de token num
    # código que está correto.
    # Default "[]" mantém compatível com manifesto antigo, que não traz
    # o campo -- o laço abaixo simplesmente não itera.
    local additional_auth=${5:-[]}
    # A divisão blue/green a gravar, quando `action` é `traffic`. Vazio nas
    # outras ações, que nem chegam a olhar.
    local traffic_json=${6:-}
    # The addresses to take out of the state, one per line, when `action` is
    # `state_rm`. Empty for every other action.
    local state_rm_addresses=${7:-}
    # The manifest's `credentials` entries, one per account the state uses, the
    # state's own among them. When present they replace auth_json and
    # additional_auth for the sign-in; see sign_in_credentials. "[]" for a
    # manifest that does not bring them.
    local credentials_json=${8:-[]}
    # The manifest's `state_rm.move_to`, when the removal moves the resources to
    # another state (`move_to_state`). Empty for every other action.
    local state_mv_json=${9:-}
    # The manifest's `code`, on a state whose code the customer's agent writes:
    # `files`, what an apply may apply (refuse_unchecked_code), and `base`, the
    # commit a code import compares with (publish_code_plans).
    local code_json=${10:-}
    # The folder the manifest's state paths start from, for the destination of a
    # move: the subshell below goes into this state's own folder.
    local repo_root
    repo_root=$(pwd)
    local label="[$path]"

    local color=$BLUE
    if [ "$provider" == "azure" ]; then color=$CYAN; fi
    if [ "$provider" == "cloudflare" ]; then color=$GREEN; fi
    if [ "$provider" == "google" ]; then color=$YELLOW; fi
    if [ "$provider" == "oci" ]; then color=$RED; fi

    (
        cd "$path" || { echo -e "${RED}❌ ERROR: folder not found: $path${NC}"; exit 1; }

        # The provider configurations the state uses, for the report that closes
        # it. A trap, so the apply that fails halfway also writes what it left.
        # The R2 sign-in below arms its own EXIT trap and calls this one too.
        trap 'record_state_providers "$path" "$action"' EXIT

        # =========================================================
        # 🔍 DEBUG LOG: LISTANDO ARQUIVOS ANTES DO TERRAFORM
        # =========================================================
        echo -e "${CYAN}---------------------------------------------------${NC}"
        echo -e "${CYAN}🔎 [DEBUG] Listing files on the runner (${path}):${NC}"
        echo -e "${CYAN}Absolute path: $(pwd)${NC}"
        ls -la
        echo -e "${CYAN}---------------------------------------------------${NC}"

        # Before anything that could change the account or the state.
        if [ "$action" == "apply" ]; then
            refuse_unchecked_code "$path" "$action" "$code_json" "$label" || exit 1
        fi

        # ---------------------------------------------------------
        # PASSO 1: TERRAFORM INIT
        # ---------------------------------------------------------
        echo -e "${color}▶️ ${label} Initializing backend (state)...${NC}"

        # ---------------------------------------------------------
        # PASSO 1: TERRAFORM INIT
        # ---------------------------------------------------------
        echo -e "${color}▶️ ${label} Initializing backend (state)...${NC}"

        # O ARQUIVO QUE UMA FUNCAO IMPORTADA APONTA.
        #
        # `aws_lambda_function` exige em configuracao um de `filename`,
        # `image_uri` ou `s3_bucket`, e uma funcao importada nao responde por
        # nenhum: a AWS devolve uma URL assinada para baixar o pacote atual,
        # nunca de onde ele veio. O diagrama entao declara um arquivo
        # provisorio e ignora ele e o hash que sai dele -- o codigo continua
        # sendo o que ja esta rodando, e o Terraform cuida so das
        # configuracoes da funcao.
        #
        # O provider abre esse arquivo para calcular o hash, mesmo com
        # `ignore_changes`. Ele nao vai para o repositorio de proposito: e um
        # ZIP vazio de 22 bytes, sem conteudo nenhum, e commita-lo seria
        # guardar um artefato que ninguem le. Escrito aqui, uma vez por
        # execucao, so quando a configuracao o menciona.
        if write_imported_lambda_placeholder; then
            echo -e "${color}   wrote the placeholder archive an imported function points at${NC}"
        fi

        # Limpa ambiente para garantir que o Init use apenas o profile
        unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION

        # SOLUÇÃO DO PROBLEMA DE LOCK:
        # Injetamos '-backend-config="profile=backend"'
        # Isso força o Terraform a salvar no .terraform/terraform.tfstate que
        # ele DEVE usar o profile 'backend' para operações de estado (S3/Dynamo),
        # ignorando as variáveis de ambiente que vamos carregar no passo 2.
        # That is the s3 backend. The gcs backend gets the state bucket's
        # credential file the same way, for the same reason: see
        # `backend_init_args`.

        # Via `_stream_cmd` pelo mesmo motivo que o plan: é ele que grava o log
        # de onde a mensagem de erro é lida. Sem isso, um init que falha por
        # credencial ou backend chegava ao diagrama como plano velho, igual a
        # todas as outras falhas.
        INIT_STATUS=0

        # No backend block, no Terraform: see `remote_backend_names`. Scan,
        # traffic and the import draft are left out: none of them writes state.
        # See `runs_without_backend`.
        # The reason goes to the file the app reads for this action, so the
        # refusal reaches the diagram instead of only the Actions log.
        if ! runs_without_backend "$action" && [ -z "$(remote_backend_names)" ]; then
            {
                echo "Error: no backend block in this state's Terraform code"
                echo ""
                echo "No .tf file in ${path} declares a backend block. Terraform would keep the"
                echo "state on this runner and discard it when the run ends: what an apply creates"
                echo "would belong to no state, and a destroy would delete nothing. Nothing ran."
                if [ "$action" == "destroy" ]; then
                    echo "A destroy runs the main.tf already in the repository. Compile the state and"
                    echo "run a plan, which sends the compiled code to the repository, then destroy it."
                elif [ "$action" == "state_rm" ]; then
                    echo "A removal from the state runs on the main.tf already in the repository. Compile"
                    echo "the state and run a plan, which sends the compiled code to the repository, then"
                    echo "remove the resources again."
                else
                    echo "Compile the state again and run it again."
                fi
                echo "If the compiled code still has no backend block, connect the GitOps Workspace"
                echo "to the bucket that holds the states."
            } | tee ./.struct8-live.log
            case "$action" in
                plan|drift|code_import) publish_plan_failure "$path" init "./.struct8-live.log" ;;
                apply)      publish_apply_failure "$path" apply "./.struct8-live.log" ;;
                destroy)    publish_destroy_failure "$path" destroy "./.struct8-live.log" ;;
                state_rm)   publish_state_rm_failure "$path" state_rm "./.struct8-live.log" ;;
            esac
            exit 1
        fi

        # The credential init hands the backend depends on which backend the
        # code declares and where the GitOps Workspace keeps its states. Written
        # straight to the log file, and not through a pipe: a pipe would run the
        # function in a subshell, and BACKEND_INIT_ARGS would not come back.
        # An action with no backend gets none, and init keeps the draft local.
        BACKEND_INIT_ARGS=()
        if ! runs_without_backend "$action"; then
            if ! backend_init_args > ./.struct8-live.log; then
                cat ./.struct8-live.log
                publish_state_refusal "$path" "$action" "./.struct8-live.log"
                exit 1
            fi
        fi

        if [ "$action" == "scan" ]; then
            # A scan is not Terraform. Its folder holds the manifest and the
            # scope and no `.tf` at all, so there is no configuration for init
            # to initialise. It also neither reads nor writes state, which is
            # what makes it the one action here that does not need the backend.
            echo -e "${color}⏭️  ${label} Scan: no Terraform in this folder, skipping init.${NC}"
        elif [ "$action" == "scan_cluster" ]; then
            # The cluster scan, for the same reason as the account's: its folder
            # holds the manifest and the scope, and the listing goes through helm
            # and kubectl, not through Terraform.
            echo -e "${color}⏭️  ${label} Cluster scan: no Terraform in this folder, skipping init.${NC}"
        elif [ "$action" == "compare_chart" ]; then
            # The chart comparison, for the same reason: its folder holds the
            # manifest, the scope and the manifests of a Kubernetes environment,
            # and the comparison goes through kubectl, not through Terraform.
            echo -e "${color}⏭️  ${label} Chart comparison: no Terraform in this folder, skipping init.${NC}"
        elif [ "$action" == "traffic" ]; then
            # Same reason as scan, from the other side: the folder DOES hold
            # Terraform, but moving the traffic split does not go through it.
            # The resource was created by an earlier apply with `value` in
            # `ignore_changes`, and what runs here is a single API call. An init
            # would download providers and take the state lock for nothing --
            # and taking the lock would make a percentage tweak collide with a
            # deploy running next door.
            echo -e "${color}⏭️  ${label} Traffic: not a Terraform operation, skipping init.${NC}"
        else
            # ---------------------------------------------------------------
            # DEPENDENCY LOCK. Without `.terraform.lock.hcl` beside main.tf, every
            # run downloads whichever provider release satisfies the version
            # constraint and trusts it -- a binary from the registry, chosen anew
            # each time, running with the deploy role's rights. The lock records
            # the checksums of the releases that were used, and once it is in the
            # repository `terraform init` refuses a package that does not match
            # them ("doesn't match any of the checksums previously recorded"),
            # readonly or not. `-lockfile=readonly` adds the other half: init may
            # not rewrite the file on its own.
            #
            # Three cases, in order of how often they happen:
            #   * lock present, configuration unchanged: readonly init, the
            #     recorded versions are reused, the file is not touched.
            #   * lock present, the provider SET or its versions changed in the
            #     workspace: readonly fails with "does not match configured version
            #     constraint", "Inconsistent dependency lock file", or -- when a
            #     provider is ADDED rather than moved -- "Provider dependency changes
            #     detected". Adding is what a Lambda taking its code from a repository
            #     does to a state that had only AWS: it brings hashicorp/archive for
            #     the archive_file. That is the customer's own
            #     change, so init runs again with -upgrade -- the only way Terraform
            #     re-selects a version the lock already pins -- records the new
            #     selection, and the file goes to the repository with this run.
            #     ONLY those messages take this path; a checksum mismatch fails the
            #     run like any other init failure -- which is the point.
            #   * no lock, the state's first run: init records one and it goes to
            #     the repository.
            # publish-gitops.sh commits the paths this run appends to
            # .needs_lock_commit. Measured 2026-09-04 with terraform 1.15.8; the
            # runner's 1.5.7 wording is covered by the same phrases -- and the
            # added-provider one was measured on the runner itself on 2026-09-05,
            # on an apply that installed both providers and then refused to record
            # the new one.
            # ---------------------------------------------------------------
            if [ -f .terraform.lock.hcl ]; then
                _stream_cmd terraform init -reconfigure -input=false -lockfile=readonly \
                    "${BACKEND_INIT_ARGS[@]}" || INIT_STATUS=$?
                if [ $INIT_STATUS -ne 0 ] && grep -qE "$PROVIDER_SET_CHANGED" ./.struct8-live.log; then
                    echo -e "${YELLOW}🔏 ${label} Provider set changed in the workspace; recording a new dependency lock.${NC}"
                    INIT_STATUS=0
                    _stream_cmd terraform init -reconfigure -input=false -upgrade \
                        "${BACKEND_INIT_ARGS[@]}" || INIT_STATUS=$?
                    if [ $INIT_STATUS -eq 0 ]; then
                        printf '%s\n' "$path/.terraform.lock.hcl" >> "$GITHUB_WORKSPACE/.needs_lock_commit"
                    fi
                fi
            else
                _stream_cmd terraform init -reconfigure -input=false \
                    "${BACKEND_INIT_ARGS[@]}" || INIT_STATUS=$?
                if [ $INIT_STATUS -eq 0 ] && [ -f .terraform.lock.hcl ]; then
                    echo -e "${color}🔏 ${label} Dependency lock recorded; it goes to the repository with this run.${NC}"
                    printf '%s\n' "$path/.terraform.lock.hcl" >> "$GITHUB_WORKSPACE/.needs_lock_commit"
                fi
            fi
        fi

        if [ $INIT_STATUS -ne 0 ]; then
            # Só plan e drift: é o arquivo que ESSAS duas ações publicam e que o
            # diagrama lê. Publicá-lo a partir de um apply faria a próxima
            # leitura de plan atribuir a um plan uma falha que não foi dele.
            if [ "$action" == "plan" ] || [ "$action" == "drift" ] || [ "$action" == "code_import" ]; then
                publish_plan_failure "$path" init "./.struct8-live.log"
            # The removal's file is its own, so no other action's reader can
            # take this failure for its answer.
            elif [ "$action" == "state_rm" ]; then
                publish_state_rm_failure "$path" init "./.struct8-live.log"
            fi
            exit $INIT_STATUS
        fi

        # ---------------------------------------------------------
        # REMOVAL FROM THE STATE: leaves before the credentials
        # ---------------------------------------------------------
        # Here, before PASSO 2, on purpose. `state rm` touches only the state,
        # which init already reached with the backend's credentials. Signing in
        # to the state's own cloud would add one more way to fail, to an action
        # that exists for the runs where something about that cloud already
        # fails. See `remove_from_state`.
        #
        # A move to another state signs in first and leaves after PASSO 2: it
        # plans both states before writing them, and a plan reads the cloud.
        # See `move_to_state`.
        if [ "$action" == "state_rm" ] && ! is_state_move "$state_mv_json"; then
            remove_from_state "$path" "$state_rm_addresses" "$label" "" "$repo_root" || exit $?
            exit 0
        fi

        # ---------------------------------------------------------
        # PASSO 2: PREPARAÇÃO DO TARGET
        # ---------------------------------------------------------

        # A manifest with `credentials` entries signs in to every account the
        # state uses here, in one step; the blocks below that sign in by
        # provider are skipped. Without them, the state works on its own copy of
        # the AWS CLI files before those blocks write a profile.
        local signed_in_by_entries=0
        if [ -n "$credentials_json" ] && [ "$credentials_json" != "[]" ] && [ "$credentials_json" != "null" ]; then
            sign_in_credentials "$path" "$action" "$credentials_json" "$label" || exit 1
            signed_in_by_entries=1
        else
            isolate_aws_profiles || { echo "❌ Error: could not copy the AWS CLI files for $path."; exit 1; }
        fi

        # Cloudflare handling
        if [ "$provider" == "cloudflare" ]; then
          if [ "$signed_in_by_entries" == "0" ]; then
            # Prioriza o secret_name vindo do manifest, se não existir, usa o fallback antigo
            local secret_key=$(echo "$auth_json" | jq -r '.secret_name // empty')

            if [ -z "$secret_key" ]; then
                local acc_id=$(echo "$auth_json" | jq -r '.account_id')
                secret_key="AUTH_CLOUDFLARE_${acc_id}"
            fi

            echo "🔑 Looking up secret: $secret_key"
            local token=$(echo "$SECRETS_CONTEXT" | jq -r --arg key "$secret_key" '.[$key]')

            if [ "$token" == "null" ] || [ -z "$token" ]; then
                echo "❌ Error: secret '$secret_key' not found."
                exit 1
            fi
            export CLOUDFLARE_API_TOKEN="$token"
          fi

            # Escrever OBJETO no R2 não passa por este token: o conteúdo entra
            # pelo endpoint S3 da conta, que só aceita assinatura SigV4. Quando
            # o HCL gerado pede esse par, ele é cunhado agora, vive alguns
            # minutos e é revogado pelo trap -- ver scripts/auth/r2.sh.
            #
            # O trap é armado ANTES do mint, e não depois: uma falha no meio da
            # criação já pode ter deixado o token de pé na conta.
            if r2_state_needs_credentials; then
                trap 'r2_revoke_ephemeral_credentials; record_state_providers "$path" "$action"' EXIT
                r2_mint_ephemeral_credentials "$(echo "$auth_json" | jq -r '.account_id')" "$label"
                r2_verify_credentials "$(echo "$auth_json" | jq -r '.account_id')"
            fi
        fi

        # Credenciais ADICIONAIS (nuvens estrangeiras usadas por este state).
        #
        # Mantido SEPARADO do bloco acima de propósito: aquele é o caminho
        # do provider próprio, já em produção, e não muda aqui. A pequena
        # duplicação é o preço de não mexer no que funciona.
        #
        # `< <(...)` e não `... | while`: um pipe roda o laço em SUBSHELL,
        # e os `export` morreriam com ela -- o terraform rodaria sem os
        # tokens, sem erro nenhum no log.
        if [ "$signed_in_by_entries" == "0" ] && [ -n "$additional_auth" ] && [ "$additional_auth" != "[]" ]; then
            while IFS= read -r extra; do
                [ -z "$extra" ] && continue
                local extra_provider=$(echo "$extra" | jq -r '.provider')

                # AWS não tem secret: a conta estrangeira é alcançada pelo MESMO
                # OIDC do GitHub que este state já usa na conta dele, assumindo na
                # outra conta a role Struct8-Gitops-{org}-{repo}. Sai daqui um
                # profile nomeado `acct_<id>`, que é exatamente o nome que o
                # `provider "aws"` aliasado do HCL procura -- os dois lados têm que
                # concordar nessa string, então mudar o formato aqui exige mudar
                # registerAccountProviderAlias no gerador AWS junto.
                #
                # Este ramo sai ANTES da busca de secret de propósito: passar por
                # ela procuraria AUTH_AWS_<conta> no SECRETS_CONTEXT e abortaria o
                # apply por uma secret que não existe nem deveria existir.
                if [ "$extra_provider" == "aws" ]; then
                    local extra_role=$(echo "$extra" | jq -r '.role_arn // empty')
                    local extra_acct=$(echo "$extra" | jq -r '.account_id // empty')
                    local extra_region=$(echo "$extra" | jq -r '.region // "us-east-1"')

                    if [ -z "$extra_role" ] || [ -z "$extra_acct" ]; then
                        echo "❌ Error: additional AWS credential without role_arn/account_id (required by $path)."
                        exit 1
                    fi

                    echo "🔑 Additional credential (aws): account $extra_acct -> profile acct_${extra_acct}"
                    auth_aws "{\"role_arn\": \"$extra_role\", \"region\": \"$extra_region\"}" "acct_${extra_acct}"

                    # Confere que o profile ficou utilizável, em vez de deixar o
                    # terraform descobrir depois. `auth_aws` monta as credenciais
                    # com `local creds=$(aws sts ...)`, e o `local` MASCARA o
                    # código de saída: um assume-role recusado não aborta nada --
                    # o jq extrai vazio e o profile é gravado sem chave nenhuma.
                    # Sem esta conferência, a falha mais provável deste caminho (a
                    # conta destino ainda não conectada ao workspace) chegaria ao
                    # usuário como um erro do provider AWS, sem dizer qual conta.
                    if ! aws sts get-caller-identity --profile "acct_${extra_acct}" > /dev/null 2>&1; then
                        echo "❌ Error: could not sign in to AWS account $extra_acct as $extra_role (required by $path)."
                        echo "   Connect that account to this GitOps workspace before deploying a state that uses resources in it."
                        exit 1
                    fi
                    continue
                fi

                # Google Cloud has no secret either. The app sends the foreign
                # project's identity under the names of a Google state's
                # target_auth (`workload_identity_provider`, `service_account`),
                # and the sign-in is the one a Google state does: auth_google
                # writes the credential file and exports
                # GOOGLE_APPLICATION_CREDENTIALS, which the google provider reads.
                # The provider block names the project; `account_id` is only
                # used in the messages.
                #
                # One credential file per run: the state's own sign-in, below,
                # would replace this one, so the app sends no Google entry for a
                # Google state.
                if [ "$extra_provider" == "google" ]; then
                    local extra_project=$(echo "$extra" | jq -r '.account_id // empty')
                    echo "🔑 Additional credential (google): project $extra_project"
                    AUTH_FAILURE_MESSAGE=""
                    if ! auth_google "$extra" "target"; then
                        {
                            if [ -n "$AUTH_FAILURE_MESSAGE" ]; then
                                printf '%s\n' "$AUTH_FAILURE_MESSAGE"
                            else
                                echo "Error: could not sign in to the Google Cloud project ${extra_project}"
                            fi
                            echo ""
                            echo "This state also writes into the Google Cloud project ${extra_project}, and this was that project's sign-in."
                            echo "No resource was changed."
                        } | tee ./.struct8-live.log
                        publish_state_refusal "$path" "$action" "./.struct8-live.log"
                        exit 1
                    fi
                    continue
                fi

                local extra_secret=$(echo "$extra" | jq -r '.secret_name // empty')

                if [ -z "$extra_secret" ]; then
                    local extra_acc=$(echo "$extra" | jq -r '.account_id')
                    local extra_up=$(echo "$extra_provider" | tr '[:lower:]' '[:upper:]')
                    extra_secret="AUTH_${extra_up}_${extra_acc}"
                fi

                echo "🔑 Additional credential ($extra_provider): $extra_secret"
                local extra_token=$(echo "$SECRETS_CONTEXT" | jq -r --arg key "$extra_secret" '.[$key]')

                if [ "$extra_token" == "null" ] || [ -z "$extra_token" ]; then
                    echo "❌ Error: secret '$extra_secret' not found (required by $path)."
                    exit 1
                fi

                case "$extra_provider" in
                    cloudflare)
                        export CLOUDFLARE_API_TOKEN="$extra_token"
                        ;;
                    stripe)
                        # The stripe/stripe provider reads its key from this
                        # variable when the provider block sets no api_key, which
                        # is how the app writes it: a key in the block would land
                        # in the plan file and in the logs.
                        export STRIPE_API_KEY="$extra_token"
                        ;;
                    *)
                        # Falha alto: seguir sem a variável faria o apply
                        # quebrar depois, com uma mensagem do provider que
                        # não aponta pra cá.
                        echo "❌ Error: additional provider '$extra_provider' has no environment variable mapped in this engine."
                        exit 1
                        ;;
                esac
            done < <(echo "$additional_auth" | jq -c '.[]')
        fi

        # After the manifest's own credentials, which it never replaces: a
        # provider the state still uses and nothing above signed in to. Scan
        # and traffic are left out because neither runs init or reads state.
        # See `sign_in_providers_left_in_state`.
        if [ "$action" != "scan" ] && [ "$action" != "traffic" ]; then
            sign_in_providers_left_in_state "$label"
        fi

        local script_file="$AUTH_SCRIPTS/${provider}.sh"

        if [ "$signed_in_by_entries" == "1" ]; then
            if [ "$provider" == "aws" ]; then
                debug_auth_status "TARGET AUTH"
            fi
        elif [ -f "$script_file" ]; then
            echo "🔶 Authenticating $provider (target)..."
            source "$script_file"

            # A sign-in that fails used to end the state under `set -e` with
            # nothing published, and the diagram kept showing the previous plan.
            # The reason now goes to the file the app reads. auth_google leaves
            # it in AUTH_FAILURE_MESSAGE; a script that leaves none gets the
            # generic line.
            AUTH_FAILURE_MESSAGE=""
            AUTH_STATUS=0
            "auth_${provider}" "$auth_json" "target" || AUTH_STATUS=$?
            if [ $AUTH_STATUS -ne 0 ]; then
                {
                    if [ -n "$AUTH_FAILURE_MESSAGE" ]; then
                        printf '%s\n' "$AUTH_FAILURE_MESSAGE"
                    else
                        echo "Error: could not sign in to the state's cloud (${provider})"
                        echo ""
                        echo "The sign-in ended with status ${AUTH_STATUS}."
                    fi
                    echo "No resource was changed."
                } | tee ./.struct8-live.log
                publish_state_refusal "$path" "$action" "./.struct8-live.log"
                exit 1
            fi

            # Debug: Mostra que agora estamos logados como TARGET
            if [ "$provider" == "aws" ]; then
                debug_auth_status "TARGET AUTH"
            fi
        else
            if [ "$provider" != "cloudflare" ]; then
                 echo "⚠️  Warning: no authentication script found for '$provider'."
            fi
        fi

        # ---------------------------------------------------------
        # MOVE TO ANOTHER STATE: leaves after the credentials
        # ---------------------------------------------------------
        # The removal without a move left before PASSO 2. A move plans the
        # source and the destination over the moved states before it writes
        # either, and those plans read the cloud with these credentials.
        if [ "$action" == "state_rm" ]; then
            remove_from_state "$path" "$state_rm_addresses" "$label" "$state_mv_json" "$repo_root" || exit $?
            exit 0
        fi

        # ---------------------------------------------------------
        # DIVISÃO BLUE/GREEN: sai antes do Terraform
        # ---------------------------------------------------------
        # Aqui em cima porque tudo abaixo é Terraform, e isto não é. As
        # credenciais do cliente já estão no ambiente -- é esse o único motivo
        # de a escrita acontecer no runner e não no navegador.
        if [ "$action" == "traffic" ]; then
            if [ -z "$traffic_json" ]; then
                echo "❌ ${label} traffic: the state carries no traffic block in the manifest."
                exit 1
            fi
            apply_traffic_split "$traffic_json" "$provider" "$label" || exit 1
            echo -e "${GREEN}✅ ${label} Traffic split written.${NC}"
            exit 0
        fi

        # ---------------------------------------------------------
        # PASSO 3: EXECUÇÃO DO TERRAFORM
        # ---------------------------------------------------------
        echo -e "${color}▶️ ${label} Running terraform $action...${NC}"

        if [ "$action" == "plan" ] || [ "$action" == "drift" ] || [ "$action" == "code_import" ]; then
          # `drift` roda o MESMO plan, com uma pergunta diferente: -refresh-only
          # compara o state com a nuvem e ignora o que o código pede, então o que
          # sai é só o que mudou por fora. Sem ele, o plano responde as duas
          # coisas de uma vez e não dá pra separar quem causou o quê.
          PLAN_EXTRA_FLAGS=""
          if [ "$action" == "drift" ]; then
            PLAN_EXTRA_FLAGS="-refresh-only"
          fi

          # -out grava o plano num arquivo pra ele poder ser relido como JSON.
          # NÃO usar -detailed-exitcode: ele faz "há mudanças" virar exit 2, o que
          # marcaria como FALHA todo plan que encontrasse algo -- exatamente o caso
          # normal. O comportamento de saída do plan continua o de antes.
          #
          # `|| PLAN_STATUS=$?` é o que torna a falha CAPTURÁVEL -- ver a mesma
          # correção em run_tf_with_stale_lock_recovery. Antes disto o shell
          # morria no plan que falhava e a linha abaixo nunca via valor diferente
          # de zero.
          PLAN_STATUS=0
          run_tf_with_stale_lock_recovery terraform plan -input=false $PLAN_EXTRA_FLAGS -out=cloudman.tfplan || PLAN_STATUS=$?

          if [ $PLAN_STATUS -eq 0 ] && [ -f "cloudman.tfplan" ]; then
            echo -e "${color}📄 ${label} Converting the plan to JSON for the front end...${NC}"

            # stderr num arquivo, e não em /dev/null: é a única cópia da razão
            # pela qual a conversão falhou, e sem ela o diagrama receberia um
            # aviso sem o motivo. Continua fora do console, como antes.
            if terraform show -json cloudman.tfplan > cloudman.plan.raw.json 2>./.struct8-show.log; then
              # ---------------------------------------------------------------
              # REDAÇÃO — roda ANTES de qualquer commit, e é o motivo deste bloco
              # existir. `terraform show -json` NÃO mascara valor sensível: ele
              # entrega o valor e apenas o SINALIZA em before_sensitive/
              # after_sensitive. Como este arquivo é commitado no repositório do
              # cliente, gravá-lo cru colocaria segredo no histórico do git, onde
              # apagar depois não resolve.
              #
              # Duas defesas somadas:
              # 1. Só sobrevivem os campos que o front-end lê. prior_state,
              #    planned_values e configuration carregam o estado inteiro da
              #    infraestrutura -- some com eles corta a maior parte da
              #    exposição de uma vez.
              #
              #    `timestamp` é um dos que o front-end lê, e a lista fechada o
              #    estava derrubando: é a hora em que o Terraform CRIOU o plano, e
              #    dela sai a tarja de idade no diagrama ("Plan há 2 horas"). Sem
              #    ela o diagrama não tem como dizer o quanto a leitura de drift
              #    envelheceu -- e a hora em que alguém baixou o arquivo não
              #    responde isso, pode haver dias entre as duas. Escalar, não
              #    carrega nada da infraestrutura: entra sem custo de exposição.
              #
              #    RESSALVA sobre prior_state, que continua fora: o front-end
              #    passou a consumi-lo. `driftClassifier` lê dali os
              #    `aws_security_group_rule` que este diagrama declara, para não
              #    acusar como drift uma regra que a nuvem só espelha. Sem ele a
              #    separação não acontece, e a aba Plan avisa disso em vez de
              #    classificar errado. Devolver prior_state inteiro NÃO é a saída
              #    -- seria republicar o estado completo, que é justamente o que
              #    esta defesa corta. O que caberia é projetar dali só esses
              #    recursos de regra.
              # 2. Toda folha marcada como sensível é trocada por um marcador,
              #    em before e after, incluindo dentro de bloco aninhado e lista.
              #    QUAL marcador sai depende de comparar os dois lados, e é o que
              #    preserva o sinal de mudança sem revelar valor nenhum:
              #
              #      __REDACTED_SAME__      os dois lados eram iguais
              #      __REDACTED_BEFORE__ /  divergem, e cada lado leva o seu, para
              #      __REDACTED_AFTER__     que a diferença apareça como diferença
              #
              # LIMITE (alcance): isto cobre o que o PROVIDER marcou como
              # sensível. Segredo guardado num campo comum (ex.: senha colada num
              # user_data) não é sinalizado por ninguém e passa. Nenhuma redação
              # genérica resolve isso -- quem escreve segredo em campo comum
              # precisa de sensitive/Secrets Manager.
              #
              # POR QUE TRÊS MARCADORES E NÃO UM. Até 2026-08-28 os dois lados
              # recebiam o MESMO "__REDACTED__", e uma troca de senha ficava
              # indistinguível de "não mudou" para quem lesse o arquivo depois.
              # Isso passava enquanto o diagrama só desenhava o selo por recurso.
              # Quando a recusa de adoção passou a listar campo a campo, virou uma
              # linha afirmando "(sem valor) → (sem valor)" sobre um parâmetro SSM
              # que tinha valor -- e, pior, toda adoção com recurso de campo
              # sensível era recusada, porque o leitor não tinha como distinguir
              # "não mudou" de "não dá para saber".
              #
              # O ARQUIVO ANTIGO CONTINUA LEGÍVEL, e é por isso que o caso "iguais"
              # ganhou nome novo em vez de manter o "__REDACTED__" de antes: o
              # leitor casa por PREFIXO (`/^__REDACTED/` em planExplainer.ts), e o
              # marcador antigo dos dois lados continua significando "este arquivo
              # não responde se mudou" -- leitura conservadora, e a certa para um
              # plano gravado antes desta mudança. Um leitor ANTIGO diante de um
              # arquivo novo também erra para o lado seguro: vê dois marcadores
              # iguais e diz que não sabe.
              # ---------------------------------------------------------------
              #
              # WHY IT IS PUBLISHED COMPRESSED
              #
              # The reader is the diagram, never a human browsing the repository,
              # and it goes through GitHub's contents API -- which returns an
              # EMPTY body for files over 1 MB. That limit is silent: the caller
              # gets HTTP 200 with no content and reports "the plan is not ready
              # yet", so a plan too big to fetch is indistinguishable from a run
              # still in flight. Real captures are already 150-300 KB, so gzip
              # (~15x on plan JSON) moves the ceiling far enough out to stop
              # being a concern, and shrinks what the client's history carries
              # by the same factor.
              #
              # `&&` and not a pipe: in a pipeline the exit status is gzip's, so
              # `jq` failing to redact would be masked and the guard below --
              # which exists to never publish unredacted values -- would never
              # fire. Keeping them as separate commands keeps jq's status.
              if jq -e '
                def redact($val; $twin; $sens; $side):
                  if $sens == true then
                    (if $val == $twin then "__REDACTED_SAME__"
                     elif $side == "before" then "__REDACTED_BEFORE__"
                     else "__REDACTED_AFTER__"
                     end)
                  elif ($sens | type) == "object" and ($val | type) == "object" then
                    reduce ($val | keys_unsorted[]) as $k
                      ({}; .[$k] = redact(
                             $val[$k];
                             (if ($twin | type) == "object" then $twin[$k] else null end);
                             ($sens[$k] // false);
                             $side))
                  elif ($sens | type) == "array" and ($val | type) == "array" then
                    [ range(0; $val | length) as $i
                      | redact(
                          $val[$i];
                          (if ($twin | type) == "array" then $twin[$i] else null end);
                          (($sens[$i]) // false);
                          $side) ]
                  else $val
                  end;

                def redact_change:
                  . as $c
                  | .before = redact($c.before; $c.after;  ($c.before_sensitive // false); "before")
                  | .after  = redact($c.after;  $c.before; ($c.after_sensitive  // false); "after");

                {
                  format_version:    .format_version,
                  terraform_version: .terraform_version,
                  timestamp:         .timestamp,
                  resource_changes:  [ (.resource_changes // [])[] | .change |= redact_change ],
                  resource_drift:    [ (.resource_drift   // [])[] | .change |= redact_change ]
                }
              ' cloudman.plan.raw.json > plan_result.json && gzip -9 -f plan_result.json; then
                echo -e "${color}✅ ${label} plan_result.json.gz ready (sensitive values redacted).${NC}"
                # Nothing here reaches the customer's repository. The file is
                # handed to the workflow's publish step instead, which uploads it
                # without knowing what it is.
                publish_engine_artifact "$path" plan_result.json.gz
              else
                # Sem redação confiável, NADA é publicado. Falhar de forma visível
                # é preferível a publicar um arquivo que pode conter segredo.
                echo -e "${RED}❌ ${label} Could not redact the plan JSON; refusing to publish it.${NC}"
                rm -f plan_result.json plan_result.json.gz
                # Sem log: a falha é da própria redação, e a saída do jq não
                # diria nada ao usuário. O estágio é a informação inteira -- o
                # plano rodou e não foi publicado por segurança.
                publish_plan_failure "$path" redact ""
              fi
            else
              echo -e "${YELLOW}⚠️ ${label} Could not convert the plan to JSON. The plan itself ran fine.${NC}"
              publish_plan_failure "$path" show "./.struct8-show.log"
            fi
          elif [ $PLAN_STATUS -ne 0 ]; then
            echo -e "${RED}❌ ${label} terraform plan failed.${NC}"
            publish_plan_failure "$path" plan "./.struct8-live.log"
          else
            # Saiu zero e não deixou o arquivo do plano. Sem log: o `awk` não
            # acharia marca de erro nenhuma num plan que passou, e cairia nas
            # últimas linhas de uma saída bem-sucedida -- texto que não explica
            # nada a quem lê. O estágio sozinho diz mais.
            echo -e "${RED}❌ ${label} terraform plan reported success but wrote no plan file.${NC}"
            publish_plan_failure "$path" plan ""
          fi

          # O .tfplan e o JSON cru carregam os valores NÃO redigidos. Somem sempre,
          # inclusive quando algum passo acima falhou, pra não sobrar no workspace
          # nem serem varridos por um `git add` de outro step.
          rm -f cloudman.tfplan cloudman.plan.raw.json .struct8-show.log

          # A execução continua falhando como antes -- publicar o motivo não é um
          # jeito de a falha passar. Sai DEPOIS do rm acima, senão o .tfplan não
          # redigido ficaria no workspace.
          if [ $PLAN_STATUS -ne 0 ]; then exit $PLAN_STATUS; fi

          # The import of the state's code: the same plan, whose result says what
          # the code would do to the account, and the plans of the code alone.
          if [ "$action" == "code_import" ]; then
              publish_code_plans "$path" "$code_json" "$repo_root" "$label" || exit $?
          fi

        elif [ "$action" == "apply" ]; then
          echo -e "${color}▶️ ${label} Running terraform apply...${NC}"
          # `|| APPLY_STATUS=$?`, e não a chamada solta seguida de `APPLY_STATUS=$?`:
          # com o `set -eo pipefail` do topo, um apply que falha derruba o subshell
          # NA HORA e a linha seguinte nunca roda. O valor ficava sempre 0, e não
          # havia onde publicar a falha. É o mesmo achado já documentado dentro de
          # `run_tf_with_stale_lock_recovery`.
          write_removed_resource_commands "$label"
          APPLY_STATUS=0
          apply_with_transient_retry "$label" || APPLY_STATUS=$?
          rm -f "./$REMOVED_RESOURCE_FILE"

          if [ $APPLY_STATUS -ne 0 ]; then
              publish_apply_failure "$path" apply "./.struct8-live.log"
              # A execução continua falhando como antes -- publicar o motivo não é
              # um jeito de a falha passar.
              exit $APPLY_STATUS
          fi

          # Os ids do que ficou de pé. É deles que sai o bloco `import` do teste
          # de importação, e sem isso o ciclo não fecha.
          _publish_state_manifest "$path" apply apply_result.json "$APPLY_RETRY_NOTE"

        # INÍCIO DA NOVA LÓGICA DE IMPORT (GERAÇÃO PARA REVISÃO)
        # TWO NAMES, ONE PASS. `import` is the original name and the old Import
        # tab still sends it. `read` is what the account-scan journey sends, and
        # it is the accurate one: this branch WRITES NO STATE -- it reads the
        # resources named in the import blocks and produces a draft. The step
        # that writes is `apply`, over those same blocks.
        elif [ "$action" == "import" ] || [ "$action" == "read" ]; then
          echo -e "${color}📥 ${label} Generating import draft...${NC}"

          # 1. Limpeza preventiva absoluta
          rm -f generated_resources.tf generated_resources.tf.prev import.tfplan generated_resources.json draft_plan.log draft_plan.json

          # 2. Executa a geração. O gerador de configuração é experimental e a
          # saída dele quase sempre tem conflito de HCL, então a falha aqui é
          # esperada e tratada no passo 2b -- não é motivo para derrubar o
          # pipeline. O log vai para arquivo porque 2b precisa lê-lo.
          DRAFT_STATUS=0
          terraform plan -generate-config-out=generated_resources.tf -out=import.tfplan -input=false > draft_plan.log 2>&1 || DRAFT_STATUS=$?
          cat draft_plan.log

          # 2a. OS BLOCOS DE IMPORT VÊM DE UMA VARREDURA, E UMA VARREDURA É UMA
          # FOTO. Entre a pessoa escolher os recursos e a importação rodar, algo
          # pode ter sido apagado -- e o Terraform então para. Não aquele
          # recurso: a rodada inteira. Uma instância que sumiu derruba o
          # rascunho das outras onze.
          #
          # Tirar o bloco não esconde a diferença: sobram menos recursos do que
          # os pedidos, e o canvas compara os dois números e para nisso. A
          # configuração é regerada do zero porque ela foi escrita com o recurso
          # que não existe mais.
          PRUNER="$ENGINE_PATH/scripts/prune-missing-imports.mjs"
          if [ "$DRAFT_STATUS" -ne 0 ] && [ -f "$PRUNER" ] && [ -f imports.tf ] && command -v node > /dev/null 2>&1; then
            for round in 1 2; do
              grep -q 'Cannot import non-existent remote object' draft_plan.log || break
              node "$PRUNER" imports.tf draft_plan.log || break
              echo -e "${YELLOW}⚠️ Some of the resources picked no longer exist in the account, and were left out of the draft.${NC}"
              rm -f generated_resources.tf
              DRAFT_STATUS=0
              terraform plan -generate-config-out=generated_resources.tf -out=import.tfplan -input=false > draft_plan.log 2>&1 || DRAFT_STATUS=$?
              cat draft_plan.log
              if [ "$DRAFT_STATUS" -eq 0 ]; then break; fi
            done
          fi

          # 2b. O RASCUNHO SÓ SERVE SE O ARQUIVO DE PLANO FOR ESCRITO. Sem ele
          # não há JSON, e o que chega ao front-end é o aviso do passo 3 -- que
          # se lê como "não achei nada" e não como "isto falhou".
          #
          # O que trava o plano é o próprio gerador emitindo cada atributo
          # opcional do schema no valor zero (`ipv6_cidr_block = ""`,
          # `enable_lni_at_device_index = 0`), que os validadores do provider
          # então recusam. Medido numa VPC de 12 recursos no provider 5.100.0:
          # 10 erros e nenhum plano. `sanitize-generated-config.mjs` tira esses
          # valores; cada rodada recebe os erros do plano anterior e a série
          # para assim que não houver mais o que tirar.
          if [ "$DRAFT_STATUS" -ne 0 ] && [ -f "generated_resources.tf" ]; then
            SANITIZER="$ENGINE_PATH/scripts/sanitize-generated-config.mjs"
            if [ ! -f "$SANITIZER" ] || ! command -v node > /dev/null 2>&1; then
              echo -e "${YELLOW}⚠️ Warning: the draft has HCL errors and cannot be repaired here (node or the sanitizer is missing).${NC}"
            else
              echo -e "${color}🧹 ${label} Repairing the generated HCL...${NC}"

              # ANTES DA PASSAGEM 1, e a ordem e o ponto todo.
              #
              # `aws_lambda_function` exige em configuracao um de `filename`,
              # `image_uri` ou `s3_bucket`, e a AWS nao responde por nenhum
              # deles: ela devolve uma URL assinada para baixar o pacote atual,
              # nunca de onde ele foi enviado. O gerador escreve os tres na
              # string vazia, a passagem 1 limpa os tres por estarem vazios, e
              # dai em diante nao ha mais o que completar -- so o provider
              # dizendo que falta um, sobre uma funcao que esta rodando.
              #
              # Medido em 2026-08-26 numa conta de cinco recursos: o plano
              # fechou em `3 to import` e a funcao foi uma das duas de fora.
              COMPLETER="$ENGINE_PATH/scripts/complete-lambda-source.mjs"
              if [ -f "$COMPLETER" ]; then
                node "$COMPLETER" generated_resources.tf || true
              fi

              node "$SANITIZER" generated_resources.tf || true

              # O LAÇO RODA EM `terraform validate`, NÃO EM `plan`.
              #
              # É a mesma autoridade: `ConflictsWith`, `RequiredWith` e os
              # validadores de valor são checados na validação de schema do SDK,
              # que acontece ANTES de qualquer chamada de API. Medido contra os
              # seis erros desta conta, o `validate` pega todos os seis, com o
              # texto idêntico ao do plan -- e roda sem credencial nenhuma.
              #
              # A diferença é o preço de um passe. Cada `plan` relia a conta
              # inteira, o que fazia o teto de passes virar risco de verdade:
              # cortar cedo devolvia um rascunho parcial, e cortar tarde custava
              # minutos por rodada. Um `validate` não fala com a AWS, então o
              # teto pode ser alto sem custar nada.
              #
              # Quem termina a série continua sendo o saneador, que sai com 1
              # assim que não tem mais o que tirar.
              REPAIR_PASSES=0
              for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
                if terraform validate > draft_plan.log 2>&1; then break; fi
                REPAIR_PASSES=$attempt
                node "$SANITIZER" generated_resources.tf draft_plan.log || break
              done

              # O plano volta a ser tirado UMA vez, agora que a configuração
              # passa na validação. Sem `-generate-config-out` de propósito: ele
              # recusa sobrescrever um arquivo que existe, e daqui em diante a
              # configuração É o arquivo que acabou de ser saneado.
              if terraform plan -out=import.tfplan -input=false > draft_plan.log 2>&1; then
                DRAFT_STATUS=0
                echo -e "${color}✅ Draft repaired in ${REPAIR_PASSES} local pass(es).${NC}"
              else
                cat draft_plan.log
                echo -e "${YELLOW}⚠️ Warning: the draft still has HCL errors after the repair passes.${NC}"
              fi
            fi
          fi

          # 2c. `user_data` chega ao rascunho como o SHA1 que o state guarda,
          # nunca como o conteúdo -- e o provider relê esse hash COMO SE fosse o
          # conteúdo, propondo trocar o user-data da instância pelo hash de
          # outra coisa. Remover a linha não resolve, `user_data_base64` não
          # resolve e `ignore_changes` não resolve; medido contra uma instância
          # viva, o único rascunho que fecha em `0 to change` é o que carrega o
          # script de verdade. Por isso ele é lido da conta e escrito aqui.
          if [ "$DRAFT_STATUS" -eq 0 ] && [ -f "generated_resources.tf" ]; then
            INLINER="$ENGINE_PATH/scripts/inline-user-data.mjs"
            if [ -f "$INLINER" ] && command -v node > /dev/null 2>&1 && command -v aws > /dev/null 2>&1; then
              cp generated_resources.tf generated_resources.tf.prev
              if terraform show -json import.tfplan > draft_plan.json 2>/dev/null && node "$INLINER" generated_resources.tf draft_plan.json; then
                if terraform plan -out=import.tfplan -input=false > draft_plan.log 2>&1; then
                  echo -e "${color}📝 ${label} The user-data of the imported instances is in the draft, and gets committed with it.${NC}"
                else
                  # Sem plano não há JSON, e o rascunho anterior pelo menos tinha
                  # um. A diferença de user_data volta, e é visível no plano.
                  cat draft_plan.log
                  echo -e "${YELLOW}⚠️ Warning: the draft stopped planning once the user-data was written in. Keeping the version without it.${NC}"
                  mv generated_resources.tf.prev generated_resources.tf
                  terraform plan -out=import.tfplan -input=false > draft_plan.log 2>&1 || true
                fi
              fi
              rm -f generated_resources.tf.prev draft_plan.json
            fi
          fi

          # 3. Verifica se pelo menos o arquivo .tf foi gerado (mesmo com erros de validação)
          if [ -f "generated_resources.tf" ]; then
              echo -e "${color}📄 HCL file generated. Converting it to JSON for the front end...${NC}"

              # Tenta gerar o JSON. Se falhar por erro no plano, criamos um JSON básico de sinalização
              if terraform show -json import.tfplan > generated_resources.raw.json 2>/dev/null; then
                  # ---------------------------------------------------------------
                  # SENSITIVE VALUES COME OUT BEFORE THE FILE EXISTS UNDER ITS FINAL
                  # NAME. `terraform show -json` writes every value the provider read
                  # and only FLAGS the sensitive ones (after_sensitive,
                  # sensitive_values). publish-gitops.sh commits this file to the
                  # customer's repository, so the raw output would put e.g. an SSM
                  # parameter's value into git history -- which is what the plan
                  # branch above already prevents and this branch did not: on
                  # 2026-09-04, 87 raw files were found committed in one account.
                  #
                  # Unlike the plan, the values here ARE the payload -- the diagram is
                  # rebuilt from planned_values -- so nothing is dropped wholesale.
                  # Only the leaves the plan flags as sensitive go, and they become
                  # `null`, not a marker string: the reader (ImportTab / planParser)
                  # copies values straight into the node's parameters, and a marker
                  # would be compiled into the next main.tf and written to the cloud
                  # on apply. `null` is what every unset attribute already looks like
                  # in this file.
                  #
                  # The same leaf lives in up to four sections and each is handled:
                  # resource_changes (before/after), planned_values, prior_state and
                  # configuration (constant_value). planned_values' own
                  # sensitive_values was MEASURED to miss attributes that
                  # resource_changes flags (aws_ssm_parameter.value, terraform 1.5.7),
                  # so the flags from resource_changes are applied on top, by address.
                  # Root module only, which is all the reader supports.
                  #
                  # LIMIT: this covers what the PROVIDER marks sensitive. A Lambda's
                  # environment variables are not marked (aws provider 5.x/6.x) and
                  # stay -- the same limit the plan branch has.
                  #
                  # `redacted_attributes` lists what was removed, so the diagram, or a
                  # person reading the repository, can tell "removed" from "never set".
                  # ---------------------------------------------------------------
                  if jq -e '
                    def strip($v; $s):
                      if $s == true then null
                      elif ($s | type) == "object" and ($v | type) == "object" then
                        reduce ($v | keys_unsorted[]) as $k ({}; .[$k] = strip($v[$k]; ($s[$k] // false)))
                      elif ($s | type) == "array" and ($v | type) == "array" then
                        [ range(0; $v | length) as $i | strip($v[$i]; ($s[$i] // false)) ]
                      else $v
                      end;

                    def child_flag($s; $k):
                      if $s == true then true
                      elif ($s | type) == "object" and ($k | type) == "string" then ($s[$k] // false)
                      elif ($s | type) == "array" and ($k | type) == "number" then ($s[$k] // false)
                      else false
                      end;

                    def strip_expr($e; $s):
                      if ($e | type) == "array" then
                        [ range(0; $e | length) as $i | strip_expr($e[$i]; child_flag($s; $i)) ]
                      elif ($e | type) == "object" and ($e | has("constant_value")) then
                        $e + { constant_value: strip($e.constant_value; $s) }
                      elif ($e | type) == "object" then
                        reduce ($e | keys_unsorted[]) as $k ({}; .[$k] = strip_expr($e[$k]; child_flag($s; $k)))
                      else $e
                      end;

                    def block_of($a):
                      if ($a | endswith("]")) then $a[:($a | rindex("["))] else $a end;

                    def strip_change:
                      . as $c
                      | .before = strip($c.before; ($c.before_sensitive // false))
                      | .after  = strip($c.after;  ($c.after_sensitive  // false));

                    def strip_module($flags):
                      (if has("resources") then
                         .resources |= [ .[] | . as $r
                           | .values = strip(strip($r.values; ($r.sensitive_values // false)); ($flags[$r.address] // false)) ]
                       else . end)
                      | (if has("child_modules") then .child_modules |= [ .[] | strip_module($flags) ] else . end);

                    def strip_config($byblock):
                      if has("resources") then
                        .resources |= [ .[] | . as $r
                          | if has("expressions") then
                              .expressions |= (reduce ($byblock[block_of($r.address)] // [])[] as $s (.; strip_expr(.; $s)))
                            else . end ]
                      else . end;

                    . as $plan
                    | (reduce ($plan.resource_changes // [])[] as $rc ({}; .[$rc.address] = ($rc.change.after_sensitive // false))) as $after
                    | (reduce ($plan.resource_changes // [])[] as $rc ({}; .[$rc.address] = ($rc.change.before_sensitive // false))) as $before
                    | (reduce ($plan.resource_changes // [])[] as $rc ({}; .[block_of($rc.address)] += [ ($rc.change.after_sensitive // false) ])) as $byblock
                    | (if has("resource_changes") then .resource_changes |= [ .[] | .change |= strip_change ] else . end)
                    | (if has("resource_drift")   then .resource_drift   |= [ .[] | .change |= strip_change ] else . end)
                    | (if (.planned_values.root_module? // null) != null
                       then .planned_values.root_module |= strip_module($after) else . end)
                    | (if (.prior_state.values.root_module? // null) != null
                       then .prior_state.values.root_module |= (strip_module($before) | strip_module($after)) else . end)
                    | (if (.configuration.root_module? // null) != null
                       then .configuration.root_module |= strip_config($byblock) else . end)
                    | .redacted_attributes = [ ($plan.resource_changes // [])[] | .address as $a
                        | (.change.after_sensitive // {})
                        | if (type == "object" or type == "array") then paths(. == true) else empty end
                        | ($a + "." + (map(tostring) | join("."))) ]
                  ' generated_resources.raw.json > generated_resources.json; then
                      rm -f generated_resources.raw.json
                      # THE VALUES OF A HELM RELEASE, which the provider does not
                      # flag. Importing a `helm_release` reads `metadata[0].values`,
                      # the values it was installed with, and the filter above
                      # follows the provider's flags, so they stay. They can hold a
                      # password. Same refusal as above when they cannot be removed.
                      if grep -q '"helm_release"' generated_resources.json; then
                          if ! command -v node > /dev/null 2>&1 \
                              || ! node "$ENGINE_PATH/scripts/redact-release-values.mjs" generated_resources.json; then
                              rm -f generated_resources.json
                              echo -e "${RED}❌ Critical error: could not remove the values of the Helm releases from the generated JSON; refusing to save it to the repository.${NC}"
                              exit 1
                          fi
                      fi
                      echo -e "${color}✅ JSON generated successfully (sensitive values removed).${NC}"
                  else
                      # Without a trustworthy redaction NOTHING reaches the repository:
                      # failing visibly is preferable to committing a file that may hold
                      # a secret. publish-gitops.sh only runs on success, so exiting here
                      # is what keeps the raw file out.
                      rm -f generated_resources.raw.json generated_resources.json
                      echo -e "${RED}❌ Critical error: could not remove the sensitive values from the generated JSON; refusing to save it to the repository.${NC}"
                      exit 1
                  fi
              else
                  rm -f generated_resources.raw.json
                  echo "{\"info\": \"The HCL was generated but the plan has validation errors. Review the .tf file by hand.\"}" > generated_resources.json
                  echo -e "${YELLOW}⚠️ Warning: could not generate the detailed JSON because the plan has errors.${NC}"
              fi

              echo -e "${color}⏳ ${label} Drafts are ready for review.${NC}"
              touch "$GITHUB_WORKSPACE/.needs_commit"
          else
              echo -e "${RED}❌ Critical error: terraform could not even produce the draft .tf file.${NC}"
              exit 1
          fi

        elif [ "$action" == "scan" ]; then
          echo -e "${color}🔎 ${label} Listing the account...${NC}"

          # In Node rather than bash with jq, because what comes out is a JSON
          # with two layers and what consumes it is TypeScript: keeping the shape
          # in one language is what stops the two ends from drifting apart.
          # `node` ships with the GitHub runner, but the check stays -- without
          # it the failure would surface as "the scan produced no inventory",
          # which points at the wrong thing.
          if ! command -v node > /dev/null 2>&1; then
            echo -e "${RED}❌ Critical error: node is not on this runner, and the scan needs it.${NC}"
            exit 1
          fi

          rm -f scan_inventory.json

          # No `|| true`: the script already records, inside the inventory, every
          # service the credentials could not read, and carries on. So a non-zero
          # exit means it did not reach the end -- and a partial inventory passing
          # for a complete one is the worst outcome this action has.
          node "$ENGINE_PATH/scripts/scan-account.mjs" --out scan_inventory.json

          if [ ! -f scan_inventory.json ]; then
            echo -e "${RED}❌ Critical error: the scan produced no inventory file.${NC}"
            exit 1
          fi

          SCAN_COUNT=$(jq '.items | length' scan_inventory.json 2>/dev/null || echo "?")
          SCAN_ERRORS=$(jq '.errors | length' scan_inventory.json 2>/dev/null || echo "?")
          echo -e "${color}📄 ${label} ${SCAN_COUNT} resource(s) listed, ${SCAN_ERRORS} service(s) unreadable.${NC}"

          touch "$GITHUB_WORKSPACE/.needs_scan_commit"

        elif [ "$action" == "scan_cluster" ]; then
          echo -e "${color}🔎 ${label} Listing the cluster...${NC}"

          # The Helm releases and the namespaces of one EKS cluster, for the
          # Kubernetes import, and the objects of the namespaces the scope
          # chooses. The scope (`cluster_scope.json`) names the cluster, its
          # region, the namespaces and the kinds, and the credentials are the
          # target's, from PASSO 2: `aws eks get-token` signs in with them, and
          # the role needs an access entry on the cluster. scan-cluster.mjs says
          # why each step is there; it never writes the values of a release, the
          # content of a Secret or the Helm values of an Argo CD Application.
          for tool in node helm kubectl; do
            if ! command -v "$tool" > /dev/null 2>&1; then
              echo -e "${RED}❌ Critical error: ${tool} is not on this runner, and the cluster scan needs it.${NC}"
              exit 1
            fi
          done

          rm -f cluster_inventory.json

          # No `|| true`, as for the account scan: a non-zero exit means the
          # cluster could not be read, and an empty listing must not pass for a
          # complete one.
          node "$ENGINE_PATH/scripts/scan-cluster.mjs" --out cluster_inventory.json

          if [ ! -f cluster_inventory.json ]; then
            echo -e "${RED}❌ Critical error: the cluster scan produced no listing file.${NC}"
            exit 1
          fi

          touch "$GITHUB_WORKSPACE/.needs_cluster_scan_commit"

        elif [ "$action" == "compare_chart" ]; then
          echo -e "${color}🔎 ${label} Comparing the manifests with the cluster...${NC}"

          # The manifests of a Kubernetes environment, compared with the objects
          # of one EKS cluster: for each object, whether a sync would leave it as
          # it is, change it, create it, or be refused. The scope
          # (`chart_compare_scope.json`) names the cluster, its region, the
          # namespace the environment syncs into and the folder of the manifests,
          # and the credentials are the target's, from PASSO 2, as for the cluster
          # scan. Every apply is a server dry run: nothing in the cluster changes.
          # compare-chart.mjs says why each step is there; it never writes the
          # value of a Secret.
          for tool in node kubectl; do
            if ! command -v "$tool" > /dev/null 2>&1; then
              echo -e "${RED}❌ Critical error: ${tool} is not on this runner, and the chart comparison needs it.${NC}"
              exit 1
            fi
          done

          rm -f chart_comparison.json

          # No `|| true`: a non-zero exit means nothing could be compared, and an
          # empty comparison must not pass for one that found no difference.
          node "$ENGINE_PATH/scripts/compare-chart.mjs" --out chart_comparison.json

          if [ ! -f chart_comparison.json ]; then
            echo -e "${RED}❌ Critical error: the chart comparison produced no result file.${NC}"
            exit 1
          fi

          touch "$GITHUB_WORKSPACE/.needs_chart_comparison_commit"

        elif [ "$action" == "destroy" ]; then

          # ANTES de destruir: depois, o state está vazio e não há mais como
          # dizer o que existia. Esta lista é o que a varredura por tag confere
          # depois -- não é prova de que sumiu, é contra o que perguntar.
          rm -f cloudman.destroy_targets.json
          if terraform show -json > cloudman.state.raw.json 2>/dev/null; then
            jq 'def walk_modules: (.resources // [])[] , ((.child_modules // [])[] | walk_modules);
                [ (.values.root_module // {}) | walk_modules
                  | { address, type, name, id: (.values.id // null) } ]' \
              cloudman.state.raw.json > cloudman.destroy_targets.json 2>/dev/null || true
          fi
          rm -f cloudman.state.raw.json

          # Mesma correção do apply acima: sem o `||`, o `set -e` levava o subshell
          # embora e TODO o bloco de limpeza remota abaixo era inalcançável num
          # destroy que falhasse.
          DESTROY_STATUS=0
          run_tf_with_stale_lock_recovery terraform destroy -auto-approve -input=false || DESTROY_STATUS=$?

          # O desfecho da limpeza do backend, acumulado nos três comandos abaixo.
          # `ok` até que algum falhe; o detalhe nomeia o que ficou para trás.
          CLEANUP_STATUS="ok"
          CLEANUP_DETAIL=""

          if [ $DESTROY_STATUS -eq 0 ]; then
              echo -e "${color}▶️ ${label} Destroy succeeded. Starting remote backend cleanup...${NC}"

              BACKEND_TYPE=$(jq -r '.backend.type // empty' .terraform/terraform.tfstate 2>/dev/null || true)
              if [ "$BACKEND_TYPE" == "gcs" ]; then
                  # Cloud Storage: only the state object. The destroy released
                  # its own `.tflock`, and the gcs backend keeps no checksum
                  # beside the state, so there is no second item to remove.
                  GCS_BUCKET=$(jq -r '.backend.config.bucket // empty' .terraform/terraform.tfstate)
                  GCS_OBJECT=$(gcs_object_name "$(jq -r '.backend.config.prefix // empty' .terraform/terraform.tfstate)" tfstate)
                  GCS_CREDENTIALS=$(jq -r '.backend.config.credentials // empty' .terraform/terraform.tfstate)
                  if [ -n "$GCS_BUCKET" ]; then
                      echo -e "${color}🗑️ ${label} Deleting object: gs://${GCS_BUCKET}/${GCS_OBJECT}${NC}"
                      gcs_delete_object "${GCS_CREDENTIALS:-$(google_credential_file backend)}" "$GCS_BUCKET" "$GCS_OBJECT" || { CLEANUP_STATUS="partial"; CLEANUP_DETAIL="${CLEANUP_DETAIL}state object gs://${GCS_BUCKET}/${GCS_OBJECT} kept; "; echo "⚠️ Warning: failed to delete the object in Cloud Storage."; }
                  else
                      echo -e "${color}⚠️ ${label} Bucket not found. Remote state kept.${NC}"
                      CLEANUP_STATUS="skipped"; CLEANUP_DETAIL="bucket not resolved; remote state kept"
                  fi
              # Extrai a Key EXATA e a Tabela do DynamoDB que o Terraform está usando
              elif [ -f ".terraform/terraform.tfstate" ]; then
                  S3_EXACT_KEY=$(jq -r '.backend.config.key // empty' .terraform/terraform.tfstate)
                  DYNAMODB_TABLE=$(jq -r '.backend.config.dynamodb_table // empty' .terraform/terraform.tfstate)

                  if [ -n "$BACKEND_BUCKET" ] && [ -n "$S3_EXACT_KEY" ]; then
                      # 1. REMOVE DO S3 (Para a lógica de HEAD request do Struct8 funcionar)
                      echo -e "${color}🗑️ ${label} Deleting object: s3://${BACKEND_BUCKET}/${S3_EXACT_KEY}${NC}"
                      aws s3 rm "s3://${BACKEND_BUCKET}/${S3_EXACT_KEY}" --profile backend || { CLEANUP_STATUS="partial"; CLEANUP_DETAIL="${CLEANUP_DETAIL}state object s3://${BACKEND_BUCKET}/${S3_EXACT_KEY} kept; "; echo "⚠️ Warning: failed to delete the object in S3."; }

                      # 2. REMOVE DO DYNAMODB (Para o Terraform não quebrar no próximo Apply)
                      if [ -n "$DYNAMODB_TABLE" ] && [ "$DYNAMODB_TABLE" != "null" ]; then
                          echo -e "${color}🔓 ${label} Removing the DynamoDB lock (table: ${DYNAMODB_TABLE})...${NC}"

                          # >>> NOVO — o LockID real do Terraform é "<bucket>/<key>" (SEM sufixo).
                          # O "-md5" abaixo é só o cache de checksum de consistência do S3, não é
                          # o lock em si — por isso apagamos os dois agora, não só o -md5.
                          aws dynamodb delete-item \
                              --table-name "$DYNAMODB_TABLE" \
                              --key "{\"LockID\": {\"S\": \"${BACKEND_BUCKET}/${S3_EXACT_KEY}\"}}" \
                              --region "$BACKEND_REGION" \
                              --profile backend || { CLEANUP_STATUS="partial"; CLEANUP_DETAIL="${CLEANUP_DETAIL}lock ${BACKEND_BUCKET}/${S3_EXACT_KEY} kept; "; echo "⚠️ Warning: failed to delete the real lock (or it was already gone)."; }

                          # O padrão de LockID do Terraform no S3 é sempre: <bucket>/<key>-md5
                          LOCK_ID="${BACKEND_BUCKET}/${S3_EXACT_KEY}-md5"

                          aws dynamodb delete-item \
                              --table-name "$DYNAMODB_TABLE" \
                              --key "{\"LockID\": {\"S\": \"$LOCK_ID\"}}" \
                              --region "$BACKEND_REGION" \
                              --profile backend || { CLEANUP_STATUS="partial"; CLEANUP_DETAIL="${CLEANUP_DETAIL}checksum lock ${LOCK_ID} kept; "; echo "⚠️ Warning: failed to delete the DynamoDB item, or it no longer existed."; }
                      fi
                  else
                      echo -e "${color}⚠️ ${label} Bucket or key not found. Remote state kept.${NC}"
                      CLEANUP_STATUS="skipped"; CLEANUP_DETAIL="bucket or state key not resolved; remote state kept"
                  fi
              else
                   echo -e "${color}⚠️ ${label} Terraform cache file missing. Remote state kept.${NC}"
                   CLEANUP_STATUS="skipped"; CLEANUP_DETAIL="no .terraform/terraform.tfstate to read the backend from; remote state kept"
              fi

              # Antes de apagar o cache local: o desfecho sai enquanto ainda há
              # de onde ler, e a lista de endereços foi tirada antes do destroy.
              _publish_destroy_result "$path" cloudman.destroy_targets.json "$CLEANUP_STATUS" "$CLEANUP_DETAIL"

              # The state is empty now, and the read needs the local cache that
              # the next step removes; the EXIT trap would find nothing to read.
              record_state_providers "$path" "$action"

              # 3. Limpar arquivos locais
              echo -e "${color}🧹 ${label} Removing the local terraform cache...${NC}"
              rm -rf .terraform terraform.tfstate terraform.tfstate.backup .terraform.lock.hcl
              rm -f cloudman.destroy_targets.json
          else
              echo -e "${color}❌ ${label} Terraform destroy failed. Remote cleanup was NOT performed.${NC}"
              publish_destroy_failure "$path" destroy "./.struct8-live.log"
              rm -f cloudman.destroy_targets.json
              return $DESTROY_STATUS
          fi

        else
          # NO SILENT FALL-THROUGH. Until this branch existed, an action the
          # engine does not know -- a typo, or a name the app began sending
          # before the engine learned it -- ran init and target auth, matched
          # nothing in this chain, and the run finished GREEN having done
          # nothing at all. The app was then left waiting for a file that was
          # never going to arrive, with no failure anywhere to point at.
          # `traffic` and `state_rm` are in the list even though neither reaches
          # here: both exit further up, before PASSO 3. The list says what this
          # engine serves, and leaving one out would tell a client running an
          # older engine that the name is wrong, when what is wrong is the
          # engine version.
          echo -e "${RED}❌ Unknown action '$action'. This engine serves: plan, drift, code_import, apply, destroy, import, read, scan, scan_cluster, compare_chart, traffic, state_rm.${NC}"
          exit 1
        fi
    )

    return $?
}
# ==============================================================================
# MAIN
# ==============================================================================

# RESGATANDO O CAMINHO SALVO NA MEMÓRIA DO PASSO 1
# (chega por env: MANIFEST_PATH_INPUT — ver nota no env: do step)
MANIFEST_PATH="$MANIFEST_PATH_INPUT"

# LOG CLARO PARA DEPURAÇÃO
echo "========================================================="
echo "📂 [PATH] MANIFEST RECOVERED FOR EXECUTION:"
echo "Path: $MANIFEST_PATH"
echo "========================================================="

if [ -z "$MANIFEST_PATH" ] || [ ! -f "$MANIFEST_PATH" ]; then
  echo "❌ Critical error: the manifest.json path was lost between steps, or the file is gone."
  exit 1
fi

# QUANTO CADA TRECHO LEVOU, em segundos desde o inicio do script.
#
# Existe porque a conta do tempo de um run so podia ser feita por deducao: dois
# `echo` adjacentes apareciam no log com 6 segundos entre eles, e nada dizia o
# que havia no meio. Uma linha por marco resolve, e custa nada.
_mark() { echo "⏱️  +${SECONDS}s  $1"; }

ACTION=$(jq -r '.action // "apply"' "$MANIFEST_PATH")

# Exporta para ser visível dentro do subshell do terraform init
export BACKEND_ROLE=$(jq -r '.backend_global_config.role_arn' "$MANIFEST_PATH")
export BACKEND_REGION=$(jq -r '.backend_global_config.region' "$MANIFEST_PATH")
export BACKEND_BUCKET=$(jq -r '.backend_global_config.bucket // empty' "$MANIFEST_PATH")
# The cloud of the bucket that holds the states: `aws` or `google`. A manifest
# without the field is from before Cloud Storage, so AWS.
BACKEND_PROVIDER=$(jq -r '.backend_global_config.provider // empty' "$MANIFEST_PATH")
export BACKEND_PROVIDER="${BACKEND_PROVIDER:-aws}"
export BACKEND_PROVIDER="${BACKEND_PROVIDER,,}"

# >>> NOVO — quem disparou, pro RoleSessionName (= coluna "User name" do
# CloudTrail). Ver o bloco grande em scripts/auth/aws.sh. O `// empty`
# importa: manifesto gerado antes deste campo existir devolve string
# vazia e o aws.sh cai no $GITHUB_ACTOR sozinho. `export` é obrigatório
# porque o auth do TARGET roda lá dentro do laço de estágios.
export CLOUDMAN_TRIGGERED_BY=$(jq -r '.triggered_by // empty' "$MANIFEST_PATH")

echo "⚡ Global action: $ACTION"
echo "👤 Triggered by: ${CLOUDMAN_TRIGGERED_BY:-(no field in the manifest -- falling back to $GITHUB_ACTOR)}"
# O PERFIL DO BACKEND SO SERVE AO TERRAFORM.
#
# Ele existe para o `terraform init -backend-config="profile=backend"` alcancar o
# bucket de state. Um run de `traffic` nao roda init, nao le nem grava state:
# assumir o papel por OIDC + STS custa segundos de relogio e da acesso a conta do
# state numa operacao que nao precisa dela.
#
# Vale so para o manifesto INTEIRO de traffic. Um selo viajando dentro de um
# destroy cai no `else`, porque os states daquele manifesto vao inicializar.
if [ "$ACTION" == "traffic" ]; then
    echo "⏭️  Backend profile skipped: traffic does not touch Terraform state."
else
    echo "🔑 Setting up the backend profile (${BACKEND_PROVIDER})..."
    _mark "antes do auth do backend"
    authenticate_backend "$(jq -c '.backend_global_config // {}' "$MANIFEST_PATH")"
    _mark "depois do auth do backend"
fi

# ---------------------------------------------------------
# DEPENDÊNCIAS EXTERNAS
# ---------------------------------------------------------
EXTERNAL_REPOS=$(jq -c '.external_repositories // []' "$MANIFEST_PATH")

# WHICH CODE VERSION THIS RUN CLONED
#
# One line per source: `provider:owner/repo<TAB>identifier`. Written to a FILE
# and not to a variable because the loop below runs behind a pipe (`| while`),
# and anything a subshell assigns dies with it -- that is how the first version
# of the progress report lost its token, silently.
#
# `report_state_progress` reads it and sends the contents in the first report.
# This is where version promotion starts: the canvas stores these values on the
# stage, and the next stage receives the same ones instead of looking up the tip
# of the branch again.
SOURCES_FILE="${RUNNER_TEMP:-/tmp}/cloudman_sources.tsv"
rm -f "$SOURCES_FILE"

# Sources whose requested version did NOT end up in the tree. Also a file, for
# the same reason: `exit` inside the loop would kill only the subshell, and the
# pipeline would carry on running terraform against the wrong tree -- silently,
# which is exactly what this exists to prevent. Checked after the loop, in the
# real shell.
PIN_FAILED_FILE="${RUNNER_TEMP:-/tmp}/cloudman_pin_failed.txt"
rm -f "$PIN_FAILED_FILE"

# THE CLONE TOKEN NEVER TOUCHES THE URL, SO IT NEVER LANDS IN .git/config.
#
# Until 2026-09-04 the URL was https://x-access-token:<token>@github.com/...,
# and `git clone` writes its URL to remote.origin.url -- the token stayed on the
# runner's disk, in every external checkout, for the rest of the run, readable
# by anything that could read a file (a `local-exec`, a provider). The
# credential now reaches git through its environment instead: GIT_CONFIG_* is
# read by EVERY git invocation in the loop -- clone, sparse-checkout, checkout,
# fetch, pull, and the on-demand blob fetches a --filter=blob:none clone makes
# at checkout time -- and is written nowhere. Same header actions/checkout
# uses; base64 of `x-access-token:<token>`, as GitHub's basic auth wants it.
#
# Exported BEFORE the loop because the loop runs behind a pipe, in a subshell;
# dropped right after it, in this shell, so terraform and the providers that
# run later do not inherit it either (see the SECRETS_CONTEXT block at the top).
if [ -n "${GH_CLONE_TOKEN:-}" ]; then
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.https://github.com/.extraheader"
    export GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_CLONE_TOKEN" | base64 | tr -d '\n')"
    export GIT_TERMINAL_PROMPT=0
fi

if [ "$EXTERNAL_REPOS" != "[]" ] && [ "$EXTERNAL_REPOS" != "null" ]; then
    echo "📦 Resolving external dependencies..."
    echo "$EXTERNAL_REPOS" | jq -c '.[]' | while read -r repo; do
        REPO_NAME=$(echo "$repo" | jq -r '.repo_name')
        ORG=$(echo "$repo" | jq -r '.org')
        BRANCH=$(echo "$repo" | jq -r '.branch')
        TARGET_DIR=$(echo "$repo" | jq -r '.target_dir')
        FOLDERS=$(echo "$repo" | jq -r '.folders | join(" ")')
        # Version pinned by the canvas. Empty = clone the tip of the branch,
        # which is the long-standing behaviour and what the first stage in the
        # chain does.
        COMMIT=$(echo "$repo" | jq -r '.commit // empty')
        PROVIDER=$(echo "$repo" | jq -r '.provider // "github"')
        FULL_TARGET_DIR="./$TARGET_DIR"
        REPO_URL="https://github.com/${ORG}/${REPO_NAME}.git"

        if [ ! -d "$FULL_TARGET_DIR" ]; then
            echo "⬇️  Starting sparse checkout of $ORG/$REPO_NAME..."
            git clone --depth 1 -b "$BRANCH" --filter=blob:none --no-checkout "$REPO_URL" "$FULL_TARGET_DIR"
            cd "$FULL_TARGET_DIR"
            git sparse-checkout init --cone
            git sparse-checkout set $FOLDERS
            if [ -n "$COMMIT" ]; then
                # The shallow clone brought only the tip of the branch, and the
                # pinned commit can be older. Fetching it by identifier solves
                # that without downloading the whole history -- GitHub serves a
                # single commit.
                echo "📌 Pinned to $COMMIT"
                git fetch --depth 1 --filter=blob:none origin "$COMMIT"
                git checkout --detach "$COMMIT"
            else
                git checkout "$BRANCH"
            fi
            cd - > /dev/null
        else
            echo "🔄 Updating folders in $REPO_NAME..."
            if [ -n "$COMMIT" ]; then
                echo "📌 Pinned to $COMMIT"
                (cd "$FULL_TARGET_DIR" \
                    && git sparse-checkout set $FOLDERS \
                    && git fetch --depth 1 --filter=blob:none origin "$COMMIT" \
                    && git checkout --detach "$COMMIT")
            else
                (cd "$FULL_TARGET_DIR" && git sparse-checkout set $FOLDERS && git pull origin "$BRANCH")
            fi
        fi

        # What actually ended up in the working tree, not what was asked for.
        # True for both paths: with a pinned version this confirms it arrived;
        # without one, this is the snapshot the next stage will receive.
        RESOLVED=$(cd "$FULL_TARGET_DIR" && git rev-parse HEAD 2>/dev/null) || RESOLVED=""
        if [ -n "$RESOLVED" ]; then
            printf '%s\t%s\n' "${PROVIDER}:${ORG}/${REPO_NAME}" "$RESOLVED" >> "$SOURCES_FILE"
        fi

        # Asked for one version and got another: the clone fell back to the tip
        # of the branch, and the stage would apply code that was never approved.
        # Recorded for the check right after the loop.
        if [ -n "$COMMIT" ] && [ "$RESOLVED" != "$COMMIT" ]; then
            printf '%s: requested %s, got %s\n' \
                "${ORG}/${REPO_NAME}" "$COMMIT" "${RESOLVED:-none}" \
                >> "$PIN_FAILED_FILE"
        fi
    done
fi
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT

# The property this block promises, checked rather than assumed: no .git/config
# written during the clones carries the token. `-F` and the value itself, so a
# future edit that puts it back in a URL, in any spelling, fails here and not in
# an audit. The value is never printed.
if [ -n "${GH_CLONE_TOKEN:-}" ]; then
    if find . -name .terraform -prune -o -path '*/.git/config' -type f -print0 2>/dev/null \
        | xargs -0 -r grep -lF -- "$GH_CLONE_TOKEN" 2>/dev/null | grep -q .; then
        echo "::error::The clone token was written to a .git/config on the runner. Refusing to continue."
        exit 1
    fi
    echo "🔒 Clone credential kept out of every .git/config."
fi

if [ -s "$PIN_FAILED_FILE" ]; then
    echo "::error::The pinned version could not be checked out. Nothing was applied."
    cat "$PIN_FAILED_FILE"
    echo "Check that the commit still exists in that repository."
    exit 1
fi

# ---------------------------------------------------------
# ANDAMENTO POR STATE
# ---------------------------------------------------------
# Para onde contar em que state o pipeline esta, enquanto ele corre. Vem do
# manifesto, e nao de uma configuracao aqui: quem monta o manifesto ja sabe com
# qual Worker aquele canvas fala, entao dev, test e producao acertam o proprio
# sem nada para manter sincronizado.
#
# Vazio -- manifesto antigo, ou frontend sem Worker configurado -- e o
# comportamento de sempre: nao reporta nada.
PROGRESS_URL=$(jq -r '.progress_url // empty' "$MANIFEST_PATH")

# Conta ao Struct8 que um state comecou ou terminou.
#
# Ate aqui o canvas do cliente sabia duas coisas: que empurrou, e que terminou.
# O meio -- que passa de vinte minutos num apply de EKS -- nao tinha como ser
# contado, entao os recursos do estagio inteiro ficavam com a mesma marca de "em
# execucao" do primeiro ao ultimo segundo. Cada chamada daqui apaga a marca de um
# recurso na tela, ou pinta de vermelho o que quebrou.
#
# O Worker resolve sozinho de qual canvas e de qual no e este run, cruzando
# repositorio e sha com o registro que o navegador gravou no momento do push. Por
# isso nao vai identidade nenhuma daqui -- e nem poderia: o par (repositorio, sha)
# ele tira do TOKEN, nunca do corpo, e e isso que impede um repositorio qualquer
# de escrever progresso no canvas de outra pessoa.
#
# NUNCA derruba o deploy. Sem `progress_url` nao faz nada; sem token tambem nao;
# e a chamada tem timeout curto com o erro engolido. Este script roda sob `set -e`,
# e um relatorio perdido custa uma animacao, nao uma execucao.
report_state_progress() {
    if [ -z "$PROGRESS_URL" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
        return 0
    fi

    local state_path="$1" status="$2" index="$3" total="$4"
    local token="" corpo=""
    local sources_json="" body_with_sources="" code=""
    local providers_file="" body_with_providers=""

    # Token OIDC deste run, com audiencia PROPRIA do relatorio de andamento --
    # diferente da `https://struct8.com/gitops` que o GateKeeper valida. Separar as
    # duas e o que impede um token pedido para contar progresso de ser
    # reapresentado ao GateKeeper para cunhar um token de repositorio.
    #
    # `audience`, e nao `aud`: o GitHub ignora parametro desconhecido em silencio e
    # emite a audiencia PADRAO -- ver o caso registrado no engine.yml.
    #
    # Pedido a cada relatorio, e nao uma vez no inicio: o token do Actions vale
    # minutos e um apply de EKS passa de vinte. Quem responde e o servico local do
    # runner, entao a chamada e barata perto de qualquer terraform.
    token=$(curl -sS -m 5 \
        -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
        "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=https://struct8.com/run-progress" \
        2>/dev/null | jq -r '.value // empty' 2>/dev/null) || return 0

    if [ -z "$token" ]; then
        return 0
    fi

    # The code version this run cloned, carried by the first report that gets
    # through. The clone loop wrote one line per source, as
    # `provider:owner/repo<TAB>identifier`; this folds them into the single
    # object the Worker reads.
    if [ -s "${SOURCES_FILE:-}" ]; then
        sources_json=$(jq -Rn \
            '[inputs | split("\t") | select(length == 2) | {(.[0]): .[1]}] | add' \
            < "$SOURCES_FILE" 2>/dev/null) || sources_json=""
    fi

    # Corpo enxuto de proposito: repositorio, sha e link do run saem do token, do
    # lado do Worker. Mandar de novo aqui nao adiantaria nada -- ele ignora o que
    # vier no corpo para esses tres.
    corpo=$(jq -n \
        --arg state "$state_path" \
        --arg status "$status" \
        --argjson index "$index" \
        --argjson total "$total" \
        '{
            state:  $state,
            status: $status,
            index:  $index,
            total:  $total
        }' 2>/dev/null) || return 0

    # Folded into the body already built, rather than built again with the field
    # added: two places building the same object drift apart over time. A failure
    # here keeps the original body, so progress is still reported.
    if [ -n "$sources_json" ] && [ "$sources_json" != "null" ]; then
        body_with_sources=$(printf '%s' "$corpo" \
            | jq -c --argjson sources "$sources_json" '. + { sources: $sources }' \
            2>/dev/null) || body_with_sources=""
        if [ -n "$body_with_sources" ]; then
            corpo="$body_with_sources"
        fi
    fi

    # The provider configurations the state uses, which record_state_providers
    # wrote when the state ended. Only the report that closes the state carries
    # them; a state that wrote no list sends none, and the app keeps the one it
    # has.
    if [ "$status" != "running" ]; then
        providers_file=$(state_providers_file "$state_path")
        if [ -s "$providers_file" ]; then
            body_with_providers=$(printf '%s' "$corpo" \
                | jq -c --slurpfile list "$providers_file" '. + { providers: $list[0].providers }' \
                2>/dev/null) || body_with_providers=""
            if [ -n "$body_with_providers" ]; then
                corpo="$body_with_providers"
            else
                providers_file=""
            fi
        else
            providers_file=""
        fi
    fi

    # The status code is read so the run can tell whether the version arrived.
    # Progress itself stays best-effort: a failure here never brings the pipeline
    # down.
    code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' \
        -X POST \
        -H "Authorization: Bearer ${token}" \
        -H 'Content-Type: application/json' \
        -d "$corpo" \
        "$PROGRESS_URL" 2>/dev/null) || code=""

    # Dropped only after the Worker accepted it, so a report that never arrived
    # is sent again on the next state. Without this the next stage has no version
    # to promote.
    if [ -n "$sources_json" ] && [ "$code" = "200" ]; then
        rm -f "$SOURCES_FILE"
    fi
    if [ -n "$providers_file" ] && [ "$code" = "200" ]; then
        rm -f "$providers_file"
    fi

    return 0
}

if [ -n "$PROGRESS_URL" ]; then
    echo "📡 Reporting per-state progress to the canvas."
fi

# Which state each background job belongs to.
#
# `wait` gives back an exit code and nothing else -- it does not say which
# directory the job was working in. These three lists are what turns that exit
# code back into a state, and they are the reason the parallel branch can report
# progress at all. Index k of the three describes one job.
PAR_PIDS=()
PAR_PATHS=()
PAR_IDX=()

# Waits for every job launched so far and reports each one by name.
#
# Called twice: when the batch fills up to `max_parallel`, and once more after
# the loop for whatever is left. A batch waits for its slowest member, which is
# the price of not depending on `wait -n -p` -- that flag would give a sliding
# window, and it only exists in bash 5.1+.
#
# Sets `failed` (a global of the stage loop) instead of returning it: the caller
# already reads that variable to decide whether the stage as a whole is over.
_drain_parallel_batch() {
    local k
    for k in "${!PAR_PIDS[@]}"; do
        # Condition context on purpose: with `set -e` a bare `wait` on a job that
        # exited non-zero would end the script here, and the state that failed
        # would never be reported -- the node would keep a running badge on a run
        # that is already over.
        if wait "${PAR_PIDS[$k]}"; then
            report_state_progress "${PAR_PATHS[$k]}" "ok" "${PAR_IDX[$k]}" "$STATE_TOTAL"
        else
            report_state_progress "${PAR_PATHS[$k]}" "failed" "${PAR_IDX[$k]}" "$STATE_TOTAL"
            failed=1
        fi
    done
    PAR_PIDS=()
    PAR_PATHS=()
    PAR_IDX=()
}

# ==============================================================================
# ESCALONAMENTO POR DEPENDENCIA
# ==============================================================================
# O laco de estagios abaixo e uma sequencia de barreiras: uma entrada de
# `pipeline_stages` so comeca quando a anterior terminou INTEIRA. Com as entradas
# saindo uma por onda topologica, isso faz um state esperar por gente da rodada
# anterior com quem ele nao tem relacao nenhuma -- dois ramos independentes
# andam no passo do mais lento dos dois.
#
# Aqui os states das entradas viram um conjunto so, e cada um parte assim que os
# do `depends_on` DELE terminaram. Mesmas ligacoes, mesma ordem respeitada,
# menos espera.
#
# Vale quando o manifesto pede (`pipeline_schedule.mode == "dependency"`). Sem o
# campo, nada muda: o manifesto continua trazendo as ondas e o laco de sempre as
# executa. E o que mantem um engine antigo correto diante de um manifesto novo.
#
# POR QUE O CODIGO DE SAIDA VEM DE ARQUIVO, E NAO DE `wait`
#
# `wait` sem -n bloqueia ate UM pid especifico terminar, que e justamente o que
# nao se pode fazer aqui: o proximo a liberar vaga e desconhecido. `wait -n -p`
# resolveria, mas so existe no bash 5.1+, e este script nao escolhe o runner.
# Cada job gravando o proprio codigo de saida num arquivo funciona em qualquer
# bash, e nao depende de quando o shell recolhe o filho.
SCH_PATH=()
SCH_PROVIDER=()
SCH_TARGET_AUTH=()
SCH_ADD_AUTH=()
SCH_CREDENTIALS=()
SCH_ACTION=()
SCH_TRAFFIC=()
SCH_STATE_RM=()
SCH_STATE_MV=()
SCH_CODE=()
SCH_DEPS=()
SCH_STATUS=()
SCH_PID=()
SCH_DONE_DIR=""
SCH_RODANDO=0

# 0 quando todo o `depends_on` do state $1 ja terminou com sucesso.
#
# Dependencia que nao esta no conjunto e ignorada: o state nao foi enviado neste
# push, nunca vai reportar, e esperar por ele penduraria o run ate o timeout do
# Actions. Quem monta o manifesto ja descarta essas, e isto e a segunda linha.
_deps_satisfeitas() {
    local idx="$1" dep k achado
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        achado=""
        for k in "${!SCH_PATH[@]}"; do
            if [ "${SCH_PATH[$k]}" == "$dep" ]; then
                achado="$k"
                break
            fi
        done
        [ -z "$achado" ] && continue
        [ "${SCH_STATUS[$achado]}" == "ok" ] || return 1
    done <<< "${SCH_DEPS[$idx]}"
    return 0
}

# Recolhe quem terminou desde a ultima passada e reporta cada um pelo nome.
# Devolve 0 se recolheu alguem -- e o sinal de que vale tentar lancar mais sem
# dormir de novo.
_recolher_terminados() {
    local k arquivo codigo recolheu=1
    for k in "${!SCH_STATUS[@]}"; do
        [ "${SCH_STATUS[$k]}" == "running" ] || continue
        arquivo="$SCH_DONE_DIR/$k"
        [ -f "$arquivo" ] || continue

        codigo=$(cat "$arquivo" 2>/dev/null || echo 1)
        case "$codigo" in ''|*[!0-9]*) codigo=1 ;; esac
        wait "${SCH_PID[$k]}" 2>/dev/null || true
        SCH_RODANDO=$((SCH_RODANDO - 1))

        if [ "$codigo" -eq 0 ]; then
            SCH_STATUS[$k]="ok"
            report_state_progress "${SCH_PATH[$k]}" "ok" "$((k + 1))" "${#SCH_PATH[@]}"
            echo "✅ State finished: ${SCH_PATH[$k]}"
        else
            SCH_STATUS[$k]="failed"
            report_state_progress "${SCH_PATH[$k]}" "failed" "$((k + 1))" "${#SCH_PATH[@]}"
            echo "::error::State ${SCH_PATH[$k]} failed"
            failed=1
        fi
        recolheu=0
    done
    return $recolheu
}

run_dependency_schedule() {
    local state path k lancados pendentes max_parallel

    max_parallel=$(jq -r '.pipeline_schedule.max_parallel // empty' "$MANIFEST_PATH")
    case "$max_parallel" in ''|*[!0-9]*) max_parallel=0 ;; esac

    # Todos os states de todas as entradas, na ordem em que aparecem. As entradas
    # continuam sendo as ondas; aqui a divisao delas nao interessa -- quem ordena
    # e o `depends_on`.
    #
    # Tudo o que o lancamento precisa sai do JSON AQUI, uma vez por state. Deixar
    # para extrair na hora de lancar poria tres `jq` dentro do laco de decisao,
    # que roda a cada volta e para cada candidato.
    while read -r state; do
        [ -z "$state" ] && continue
        SCH_PATH+=("$(echo "$state" | jq -r '.path')")
        SCH_PROVIDER+=("$(echo "$state" | jq -r '.provider')")
        SCH_TARGET_AUTH+=("$(echo "$state" | jq -c '.target_auth')")
        SCH_ADD_AUTH+=("$(echo "$state" | jq -c '.additional_auth // []')")
        SCH_CREDENTIALS+=("$(echo "$state" | jq -c '.credentials // []')")
        # A ação do state e o que ela precisa. Sem estas duas colunas um state
        # de tráfego seria lançado com a ação GLOBAL -- e num manifesto de
        # destroy isso é `terraform destroy` na pasta da loja de configuração,
        # em vez de uma escrita nela.
        SCH_ACTION+=("$(echo "$state" | jq -r '.action // empty')")
        SCH_TRAFFIC+=("$(echo "$state" | jq -c '.traffic // empty')")
        SCH_STATE_RM+=("$(echo "$state" | jq -r '(.state_rm.addresses? // []) | if type == "array" then .[] else empty end | strings')")
        SCH_STATE_MV+=("$(echo "$state" | jq -c '.state_rm.move_to? // empty')")
        SCH_CODE+=("$(echo "$state" | jq -c '.code // empty')")
        SCH_DEPS+=("$(echo "$state" | jq -r '(.depends_on // [])[]')")
        SCH_STATUS+=("pending")
        SCH_PID+=("")
    done <<< "$(jq -c '.pipeline_stages[].states[]' "$MANIFEST_PATH")"

    if [ "${#SCH_PATH[@]}" -eq 0 ]; then
        echo "⚠️  Nenhum state no manifesto. Nada a fazer."
        return 0
    fi

    SCH_DONE_DIR=$(mktemp -d)
    failed=0

    echo ""
    echo "=========================================================="
    echo "🚀 ${#SCH_PATH[@]} states, escalonados por dependência (até $max_parallel por vez)"
    echo "=========================================================="

    while true; do
        lancados=0

        # Nada novo comeca depois de uma falha. O que ja esta rodando termina --
        # `terraform apply` nao e interrompivel com seguranca -- e o run acaba.
        if [ $failed -eq 0 ]; then
            for k in "${!SCH_STATUS[@]}"; do
                [ "${SCH_STATUS[$k]}" == "pending" ] || continue
                if [ "$max_parallel" -gt 0 ] && [ "$SCH_RODANDO" -ge "$max_parallel" ]; then
                    break
                fi
                _deps_satisfeitas "$k" || continue

                path="${SCH_PATH[$k]}"

                if [ ! -d "$path" ]; then
                    echo "⚠️  Directory $path does not exist. Skipping."
                    # Conta como concluido, e nao como pendente: quem depende dele
                    # nunca sairia do lugar, e o run morreria no guarda de ciclo
                    # apontando um ciclo que nao existe.
                    SCH_STATUS[$k]="ok"
                    continue
                fi
                if [ -d ".external_modules" ]; then
                    ln -sfn "$(readlink -f .external_modules)" "$path/.external_modules"
                fi

                report_state_progress "$path" "running" "$((k + 1))" "${#SCH_PATH[@]}"
                echo "▶️  State starting: $path"
                (
                    # `set +e` aqui dentro: com o `set -e` da linha 27 o subshell
                    # morreria no terraform que falhou, sem gravar o arquivo, e o
                    # laco ficaria esperando um state que ja acabou.
                    set +e
                    run_terraform_process "$path" "${SCH_ACTION[$k]:-$ACTION}" \
                        "${SCH_TARGET_AUTH[$k]}" "${SCH_PROVIDER[$k]}" "${SCH_ADD_AUTH[$k]}" \
                        "${SCH_TRAFFIC[$k]}" "${SCH_STATE_RM[$k]}" "${SCH_CREDENTIALS[$k]}" \
                        "${SCH_STATE_MV[$k]}" "${SCH_CODE[$k]}"
                    echo "$?" > "$SCH_DONE_DIR/$k"
                ) &
                SCH_PID[$k]=$!
                SCH_STATUS[$k]="running"
                SCH_RODANDO=$((SCH_RODANDO + 1))
                lancados=$((lancados + 1))
            done
        fi

        if [ "$SCH_RODANDO" -eq 0 ] && [ "$lancados" -eq 0 ]; then
            break
        fi

        # Uma passada de recolhimento libera vaga sem dormir. Sem ninguem para
        # recolher, um segundo de espera nao pesa perto de um terraform.
        if ! _recolher_terminados; then
            sleep 1
        fi
    done

    rm -rf "$SCH_DONE_DIR"

    pendentes=0
    for k in "${!SCH_STATUS[@]}"; do
        [ "${SCH_STATUS[$k]}" == "pending" ] && pendentes=$((pendentes + 1))
    done

    if [ $failed -ne 0 ]; then
        echo "::error::Pipeline failed"
        exit 1
    fi

    if [ "$pendentes" -gt 0 ]; then
        # Sem falha, sem ninguem rodando, e ainda sobrou gente esperando: o
        # `depends_on` tem um ciclo. O canvas recusa ciclo antes de gerar o
        # manifesto, entao chegar aqui e manifesto vindo de outra origem -- e o
        # unico jeito honesto de terminar e recusando.
        echo "::error::$pendentes state(s) never became runnable -- depends_on has a cycle"
        exit 1
    fi

    echo "✅ Pipeline finished: ${#SCH_PATH[@]} states"
}

# ---------------------------------------------------------
# EXECUÇÃO DOS ESTÁGIOS
# ---------------------------------------------------------
# Qual dos dois percursos. Ausente = por rodada, que e o que o manifesto de
# qualquer versao anterior pede, e o que este script sempre fez.
SCHEDULE_MODE=$(jq -r '.pipeline_schedule.mode // "stages"' "$MANIFEST_PATH")

if [ "$SCHEDULE_MODE" == "dependency" ]; then
    run_dependency_schedule
    exit 0
fi

TOTAL_STAGES=$(jq '.pipeline_stages | length' "$MANIFEST_PATH")

_mark "comecando as etapas"

for (( i=0; i<$TOTAL_STAGES; i++ )); do
    STAGE_NAME=$(jq -r ".pipeline_stages[$i].stage_name" "$MANIFEST_PATH")
    IS_PARALLEL=$(jq -r ".pipeline_stages[$i].parallel_execution" "$MANIFEST_PATH")
    STATES_JSON=$(jq -c ".pipeline_stages[$i].states[]" "$MANIFEST_PATH")
    # Posicao do state dentro do estagio, para o canvas poder dizer "3 de 7".
    # O laco abaixo usa here-string (`<<<`), e nao pipe: ele roda neste mesmo
    # shell, entao o contador sobrevive a cada volta.
    STATE_TOTAL=$(jq ".pipeline_stages[$i].states | length" "$MANIFEST_PATH")
    STATE_INDEX=0
    # How many states of this entry may run at once. Absent or junk means no
    # ceiling, which is what an older manifest asks for: run the whole entry.
    MAX_PARALLEL=$(jq -r ".pipeline_stages[$i].max_parallel // empty" "$MANIFEST_PATH")
    case "$MAX_PARALLEL" in ''|*[!0-9]*) MAX_PARALLEL=0 ;; esac
    PAR_PIDS=()
    PAR_PATHS=()
    PAR_IDX=()

    # >>> NÃO usar "::group::" aqui. O `::group::` renderiza a seção RECOLHIDA
    # por padrão no painel do Actions — como todo o terraform (init/plan/apply/
    # destroy) rodava dentro dele, o log ficava escondido atrás de uma dobra
    # fechada durante TODA a execução. Em stage curto o grupo fechava rápido e
    # dava a impressão de funcionar; em stage longo (EKS, minutos) nunca
    # aparecia nada ao vivo — exatamente quando mais se precisa acompanhar.
    # Separador simples = output sempre visível, sem depender de dobra.
    echo ""
    echo "=========================================================="
    echo "🚀 Stage: $STAGE_NAME"
    echo "=========================================================="

    failed=0

    while read -r state; do
        path=$(echo "$state" | jq -r '.path')
        STATE_INDEX=$((STATE_INDEX + 1))
        provider=$(echo "$state" | jq -r '.provider')
        target_auth=$(echo "$state" | jq -c '.target_auth')
        # `// []` cobre o manifesto antigo, que não traz o campo.
        additional_auth=$(echo "$state" | jq -c '.additional_auth // []')
        # The sign-in entries, when the app sends them; see sign_in_credentials.
        credentials=$(echo "$state" | jq -c '.credentials // []')

        # AÇÃO DESTE STATE, quando ela difere da global.
        #
        # Existe para o selo de tráfego poder viajar no MESMO manifesto do
        # destroy que ele protege. Selar é fixar o tráfego na versão que fica,
        # antes de destruir a outra; em dois manifestos separados o canvas teria
        # de esperar o primeiro run terminar para disparar o segundo, e uma aba
        # fechada no meio deixaria o tráfego selado e o destroy nunca pedido.
        #
        # Aqui a ordem sai de graça: o engine já percorre `pipeline_stages` em
        # ordem, então o selo é a primeira entrada e o destroy vem depois. E a
        # falha cai do lado seguro -- selo que não grava aborta o run antes de
        # qualquer destroy.
        #
        # Ausente = a ação global, que é o manifesto de sempre.
        state_action=$(echo "$state" | jq -r '.action // empty')
        [ -z "$state_action" ] && state_action="$ACTION"
        traffic=$(echo "$state" | jq -c '.traffic // empty')
        # What a `state_rm` takes out of this state, one address per line. The
        # same per-state field as `traffic`, for the same reason: the action can
        # be this state's alone.
        state_rm_addresses=$(echo "$state" | jq -r '(.state_rm.addresses? // []) | if type == "array" then .[] else empty end | strings')
        # And where they go, when the removal moves them to another state.
        state_mv_json=$(echo "$state" | jq -c '.state_rm.move_to? // empty')
        # About the code of a state the customer's agent writes.
        code_json=$(echo "$state" | jq -c '.code // empty')

        if [ ! -d "$path" ]; then
             echo "⚠️  Directory $path does not exist. Skipping."
             continue
        fi
        if [ -d ".external_modules" ]; then
            ln -sfn "$(readlink -f .external_modules)" "$path/.external_modules"
        fi

        if [ "$IS_PARALLEL" == "true" ]; then
            # Reported before launching, and the launch is recorded so the exit
            # code can be traced back to this directory. Without that pairing the
            # canvas had to go dark for the whole parallel run: attributing an
            # outcome to the wrong state would clear the badge of a resource that
            # is still being created.
            report_state_progress "$path" "running" "$STATE_INDEX" "$STATE_TOTAL"
            run_terraform_process "$path" "$state_action" "$target_auth" "$provider" "$additional_auth" "$traffic" "$state_rm_addresses" "$credentials" "$state_mv_json" "$code_json" &
            PAR_PIDS+=("$!")
            PAR_PATHS+=("$path")
            PAR_IDX+=("$STATE_INDEX")

            if [ "$MAX_PARALLEL" -gt 0 ] && [ "${#PAR_PIDS[@]}" -ge "$MAX_PARALLEL" ]; then
                _drain_parallel_batch
                # Nothing new is started once something has failed. What is
                # already running finishes -- `terraform apply` cannot be
                # interrupted safely -- and the stage ends right after.
                if [ $failed -ne 0 ]; then break; fi
            fi
        else
            report_state_progress "$path" "running" "$STATE_INDEX" "$STATE_TOTAL"
            run_terraform_process "$path" "$state_action" "$target_auth" "$provider" "$additional_auth" "$traffic" "$state_rm_addresses" "$credentials" "$state_mv_json" "$code_json"
            if [ $? -ne 0 ]; then
                report_state_progress "$path" "failed" "$STATE_INDEX" "$STATE_TOTAL"
                failed=1
                break
            fi
            report_state_progress "$path" "ok" "$STATE_INDEX" "$STATE_TOTAL"
        fi
    done <<< "$STATES_JSON"

    if [ "$IS_PARALLEL" == "true" ]; then
        _drain_parallel_batch
    fi

    if [ $failed -ne 0 ]; then
        echo "::error::Stage $STAGE_NAME failed"
        exit 1
    fi

    echo "✅ Stage finished: $STAGE_NAME"
done
