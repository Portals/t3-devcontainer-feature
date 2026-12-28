import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repo = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const ubuntuImage = 'mcr.microsoft.com/devcontainers/base:ubuntu26.04';
const mode = process.argv[2] ?? 'core';
const runId = `t3-test-${mode}-${crypto.randomBytes(6).toString('hex')}`;
const scratch = fs.realpathSync(fs.mkdtempSync(path.join(process.env.RUNNER_TEMP ?? os.tmpdir(), `${runId}-`)));
const evidenceDir = process.env.T3_TEST_EVIDENCE ?? path.join(repo,'test','.work');
fs.mkdirSync(evidenceDir,{recursive:true});
const manifestPath = path.join(evidenceDir,`${runId}.json`);
const manifest = {runId,mode,scratch,daemon:null,containers:[],volumes:[],images:[],status:'active',checks:[]};
const projects=[];
const save=()=>fs.writeFileSync(manifestPath,JSON.stringify(manifest,null,2)+'\n');
const assert=(condition,message)=>{if(!condition)throw new Error(message);};
function run(command,args,{allowFailure=false,stream=false,timeout=1800000,input}={}) {
    const r=spawnSync(command,args,stream?{stdio:'inherit',timeout}:{encoding:'utf8',timeout,input,maxBuffer:8*1024*1024});
    if(r.error)throw r.error;
    if(r.status!==0&&!allowFailure)throw new Error(`${command} ${args[0]} failed (${r.status}): ${r.stderr?.trim()??''} ${r.stdout?.slice(-6000)??''}`);
    return {ok:r.status===0,code:r.status,out:r.stdout?.trim()??''};
}
function checkpoint(name){manifest.checks.push(name);save();console.log(`PASS: ${name}`);}
function register() {
    const ids=run('docker',['ps','-aq','--filter',`label=worktree.cleanup.run=${runId}`]).out.split(/\s+/).filter(Boolean);
    for(const id of ids){
        const info=JSON.parse(run('docker',['inspect',id]).out)[0];
        if(!manifest.containers.some(x=>x.id===info.Id))manifest.containers.push({id:info.Id,project:info.Config.Labels['devcontainer.local_folder'],removed:false});
        for(const mount of info.Mounts.filter(m=>m.Type==='volume'))if(!manifest.volumes.some(x=>x.name===mount.Name))manifest.volumes.push({name:mount.Name,target:mount.Destination,disposable:true,removed:false});
        if(!manifest.images.some(x=>x.id===info.Image))manifest.images.push({id:info.Image,disposable:true,removed:false});
    }
    save();
}
function project(name,{channel='stable',version='latest',image=process.env.T3_TEST_IMAGE??ubuntuImage,custom=false,features={},home=false}={}){
    const directory=path.join(scratch,name);
    fs.mkdirSync(path.join(directory,'.devcontainer','features'),{recursive:true});
    const workspace=path.join(directory,'workspace');fs.mkdirSync(workspace,{mode:0o777});fs.chmodSync(workspace,0o777);
    fs.cpSync(path.join(repo,'test'),path.join(workspace,'tests'),{recursive:true,filter:p=>!p.includes(`${path.sep}.work`)});
    const featureDirectory=path.join(directory,'.devcontainer','features','t3-code-server');
    fs.cpSync(path.join(repo,'src','t3-code-server'),featureDirectory,{recursive:true});
    const config={name:`T3 integration ${name}`,image,remoteUser:custom?'builder':'vscode',updateRemoteUserUID:!custom,
      workspaceMount:`source=${workspace},target=/workspace,type=bind`,workspaceFolder:'/workspace',
      features:{...features,'./features/t3-code-server':{channel,version,autoUpdate:version!=='latest',repairHomeOwnership:home}},
      runArgs:['--publish','127.0.0.1::3773','--shm-size=1g','--label',`worktree.cleanup.run=${runId}`]};
    if(image.startsWith('debian:'))config.features={'ghcr.io/devcontainers/features/common-utils:2':{username:'vscode',installZsh:false,installOhMyZsh:false,installOhMyZshConfig:false,upgradePackages:false},...config.features};
    if(custom){
        delete config.image;
        config.build={dockerfile:'Dockerfile',args:{TEST_UID:'1234'}};
        fs.writeFileSync(path.join(directory,'.devcontainer','Dockerfile'),`FROM ${image}\nARG TEST_UID=1234\nRUN useradd -m -u $TEST_UID -d /customHome -s /bin/bash builder\n`);
    }
    if(home)config.mounts=[{source:`${runId}-${name}-home`,target:custom?'/customHome':'/home/vscode',type:'volume'}];
    if(name==='docker'){
        config.workspaceFolder='/workspaces/repo';
        config.workspaceMount=`source=${workspace},target=${config.workspaceFolder},type=bind`;
    }
    config.containerEnv={T3CODE_SERVER_BROWSER_SANDBOX:'0'};
    if(name==='core')Object.assign(config.containerEnv,{T3CODE_HOST:'0.0.0.0',T3CODE_LAN:'true',T3CODE_TAILSCALE_SERVE:'true'});
    fs.writeFileSync(path.join(directory,'.devcontainer','devcontainer.json'),JSON.stringify(config,null,2)+'\n');
    const p={directory,config,custom};projects.push(p);return p;
}
function up(p,rebuild=false){
    try{run('devcontainer',['up','--workspace-folder',p.directory,...(rebuild?['--remove-existing-container']:[])],{stream:true});}
    finally{register();}
    waitUntilReady(p);
}
function waitUntilReady(p){
    const ready=run('devcontainer',['exec','--workspace-folder',p.directory,'bash','-lc','for attempt in {1..180}; do if t3-code-status >/dev/null 2>&1; then exit 0; fi; sleep 1; done; exit 1'],{stream:true,allowFailure:true});
    if(!ready.ok){
        const id=run('docker',['ps','-aq','--filter',`label=worktree.cleanup.run=${runId}`,'--filter',`label=devcontainer.local_folder=${p.directory}`]).out;
        // Never stream arbitrary process arguments or server logs into public CI.
        if(id&&!id.includes('\n')){
            run('docker',['exec','-u','0',id,'bash','-c',`ps -eo pid,ppid,stat,comm
                for log in /tmp/dockerd.log /tmp/containerd.log /var/log/t3-code-startup.log /var/lib/t3-code/logs/server.log; do
                    if [[ -r "$log" ]]; then
                        echo "$log"
                        tail -60 "$log" | grep -Eiv 'pair|token|credential|authorization|cookie|bearer|secret|https?://' || true
                    fi
                done`],{stream:true,allowFailure:true});
        }
        throw new Error('Managed T3 server failed readiness; see startup diagnostics above');
    }
}
function exec(p,command,{allowFailure=false,root=false}={}){
    if(root){
        const id=run('docker',['ps','-q','--filter',`label=worktree.cleanup.run=${runId}`,'--filter',`label=devcontainer.local_folder=${p.directory}`]).out;
        assert(id&&!id.includes('\n'),'Expected one owned test container');
        return run('docker',['exec','-u','0',id,'bash','-lc',command],{allowFailure});
    }
    return run('devcontainer',['exec','--workspace-folder',p.directory,'bash','-lc',command],{allowFailure});
}
function checkTelemetryDefaults(p){
    exec(p,String.raw`set -euo pipefail
        [[ "$DO_NOT_TRACK" == 1 && "$T3CODE_TELEMETRY_ENABLED" == false && "$T3CODE_OTEL_SDK_DISABLED" == true ]]
        supervisor=$(cat "$T3CODE_HOME/run/server.pid")
        child=$(pgrep -P "$supervisor" -x t3)
        [[ "$child" =~ ^[0-9]+$ ]]
        for setting in T3CODE_SERVER_BROWSER_SANDBOX=1 T3CODE_HOST=127.0.0.1 T3CODE_LAN=false T3CODE_TAILSCALE_SERVE=false DO_NOT_TRACK=1 T3CODE_TELEMETRY_ENABLED=false T3CODE_OTEL_SDK_DISABLED=true; do
            tr '\0' '\n' < "/proc/$child/environ" | grep -Fx "$setting"
        done`);
}
// Use the public T3 browser-session exchange against just this disposable
// container. Never put a pairing credential or cookie in argv, logs or evidence.
async function checkPairing(p) {
    const {id}=manifest.containers.find(item=>item.project===p.directory);
    const endpoint=run('docker',['port',id,'3773/tcp']).out;
    assert(/^127\.0\.0\.1:[1-9]\d{0,4}$/.test(endpoint),'Expected one host loopback publish');
    const base=`http://${endpoint}`;
    const request=(route,options={})=>fetch(base+route,{
        ...options,redirect:'error',signal:AbortSignal.timeout(10000)
    });
    const before=await request('/api/auth/session');
    const state=await before.json();
    assert(state.authenticated===false&&state.auth.policy==='loopback-browser','Expected a private loopback server');
    // Keep subprocess output out of the generic run() error formatter, too.
    function newCredential(){
        const link=run(path.join(repo,'pair.sh'),[p.directory],{allowFailure:true});
        assert(link.ok&&link.out.startsWith(base+'/pair#token='),'Missing local pairing URL');
        const credential=new URLSearchParams(link.out.slice(base.length+'/pair#'.length)).get('token');
        assert(credential,'Missing pairing credential');
        return credential;
    }
    async function checkSession(headers){
        const read=await request('/api/auth/session',{headers});
        const session=await read.json();
        assert(session.authenticated===true&&session.permissions.includes('preview:operate')&&
            !session.permissions.some(scope=>scope.startsWith('relay:')||scope==='access:write'),'Wrong session permissions');
    }
    let stage='browser session';
    try {
        const response=await request('/api/auth/browser-session',{
            method:'POST',headers:{'Content-Type':'application/json',Origin:base},
            body:JSON.stringify({credential:newCredential()})
        });
        assert(response.ok,'Pairing exchange failed');
        const result=await response.json();
        const cookie=response.headers.get('set-cookie')?.split(';')[0];
        assert(cookie&&result.authenticated===true,'Missing browser session');
        await checkSession({cookie});

        // A second one-time link exercises the desktop bearer flow. No cloud
        // account, agent or external page is involved.
        stage='desktop token exchange';
        const exchange=await request('/oauth/token',{method:'POST',body:new URLSearchParams({
            grant_type:'urn:ietf:params:oauth:grant-type:token-exchange',
            subject_token:newCredential(),
            subject_token_type:'urn:t3:params:oauth:token-type:environment-bootstrap',
            requested_token_type:'urn:ietf:params:oauth:token-type:access_token',
            client_device_type:'desktop'
        })});
        const token=await exchange.json();
        assert(exchange.ok&&token.token_type==='Bearer'&&token.access_token,'Missing bearer session');
        const authorization='Bearer '+token.access_token;
        await checkSession({authorization});
        stage='authenticated server browser';
        const preview=await request('/api/preview/open',{
            method:'POST',headers:{authorization,'Content-Type':'application/json'},
            body:JSON.stringify({threadId:crypto.randomUUID(),url:'http://127.0.0.1:3773/.well-known/t3/environment'})
        });
        assert(preview.ok&&(await preview.json()).target==='app','Preview was not opened in T3');
    } catch {
        throw new Error(`Local T3 ${stage} check failed`);
    }
    checkpoint('paired browser and desktop bearer sessions through loopback and opened a server preview');
}

function cleanup(){
    register();
    for(const item of manifest.containers){
        if(!run('docker',['inspect',item.id],{allowFailure:true}).ok){item.removed=true;continue;}
        const label=run('docker',['inspect','--format','{{index .Config.Labels "worktree.cleanup.run"}}',item.id]).out;
        assert(label===runId,'Container ownership changed');
        run('docker',['stop','--timeout','30',item.id],{allowFailure:true});
        const r=run('docker',['rm','--volumes',item.id],{allowFailure:true});item.removed=r.ok;
    }
    for(const item of manifest.volumes){
        if(!run('docker',['volume','inspect',item.name],{allowFailure:true}).ok){item.removed=true;continue;}
        if(run('docker',['ps','-aq','--filter',`volume=${item.name}`]).out){item.retained='still attached';continue;}
        item.removed=run('docker',['volume','rm',item.name],{allowFailure:true}).ok;
    }
    for(const item of manifest.images){
        if(run('docker',['ps','-aq','--filter',`ancestor=${item.id}`]).out){item.retained='still used';continue;}
        item.removed=run('docker',['image','rm',item.id],{allowFailure:true}).ok;
    }
    fs.rmSync(scratch,{recursive:true,force:true});save();
    assert(manifest.containers.every(item=>item.removed),'Owned test containers remain; inspect the manifest');
    assert(manifest.volumes.every(item=>item.removed),'Owned test volumes remain; inspect the manifest');
}
async function main(){
    manifest.daemon=run('docker',['context','show']).out;save();
    if(mode==='prebuilt'){
        const context=path.join(scratch,'image');fs.mkdirSync(context);
        fs.cpSync(path.join(repo,'src','t3-code-server'),path.join(context,'feature'),{recursive:true});
        fs.writeFileSync(path.join(context,'Dockerfile'),`FROM ${ubuntuImage}\nCOPY feature /tmp/feature\nRUN cd /tmp/feature && _REMOTE_USER=vscode USER=automatic VERSION=0.1.18 AUTOUPDATE=false bash install.sh && rm -rf /tmp/feature\n`);
        const image=runId+':base';run('docker',['build','--tag',image,context],{stream:true});
        manifest.images.push({id:run('docker',['image','inspect','--format','{{.Id}}',image]).out,disposable:true,removed:false});save();
        const original=run('docker',['run','--rm','--entrypoint','bash',image,'-lc','cat "$(dirname "$(cat /usr/local/share/t3-code/fallback)")/.install-receipt.json"']).out;
        const p=project('reused-image',{image,version:'0.1.18'});up(p);
        assert(exec(p,'cat "$(dirname "$(cat /usr/local/share/t3-code/fallback)")/.install-receipt.json"').out===original,'Reapplying feature replaced its verified runtime');
        const q=project('changed-image',{image,channel:'nightly'});up(q);
        exec(q,'[[ "$(find /usr/local/share/t3-code/image-runtimes -mindepth 1 -maxdepth 1 -type d | wc -l)" == 2 ]]');
        assert(JSON.parse(exec(q,'t3-code-status --json').out).receipt.version!=='0.1.18','Changed options reused the wrong runtime');
        checkpoint('prebuilt image reuses a verified runtime and supports changed options');return;
    }
    const features=mode==='node-java'?{
      'ghcr.io/devcontainers/features/node:2':{version:'20',nodeGypDependencies:false,pnpmVersion:'none'},
      'ghcr.io/devcontainers/features/java:1':{version:'25',jdkDistro:'tem'}
    }:mode==='docker'?{'ghcr.io/devcontainers/features/docker-in-docker:4':{}}:{};
    const p=project(mode,{channel:process.env.T3_TEST_CHANNEL??'stable',version:mode==='contracts'?'0.1.18':'latest',custom:mode==='node-java'||mode==='uid',home:mode==='contracts'||mode==='uid',features});
    up(p);
    const status=JSON.parse(exec(p,'t3-code-status --json').out);
    const verification=status.receipt?.verification;
    assert(status.ready&&(verification?.apiMatchesReleaseChecksum||verification?.digestSource==='release-checksums'),'Missing ready server or verification receipt');
    assert(status.receipt.bootstrap.sha256.length===64,'Missing bootstrap digest');
    exec(p,'t3-code-browser-check');checkpoint('non-root server, sandboxed browser and verification receipt');
    checkTelemetryDefaults(p);
    checkpoint('the running server inherits DO_NOT_TRACK and the T3 telemetry and OpenTelemetry opt-outs');
    if(mode==='core'||mode==='docker'){
        await checkPairing(p);
        exec(p,`bash ${p.config.workspaceFolder}/tests/local-access.sh ${mode}`);
        checkpoint('managed policy, local access restrictions, browser failures and recovery');
    }
    if(mode==='core'){
        exec(p,'bash /workspace/tests/startup-background.sh',{root:true});checkpoint('slow or failing T3 startup does not hold up the container command');
        exec(p,'bash /workspace/tests/resolve-fallback.sh');checkpoint('refused API requests fall back to verified release checksums, without downgrades or hidden failures');
        for(const status of [403,429]){
            exec(p,`bash /workspace/tests/refuse-api.sh on ${status}`,{root:true});
            const check=run('node',[path.join(repo,'scripts/update.mjs'),p.directory,'--check'],{allowFailure:true});
            const refused=exec(p,'bash /workspace/tests/refuse-api.sh off',{root:true}).out;
            assert([0,2].includes(check.code)&&/ → \d+\.\d+\.\d+/.test(check.out),`Host update check failed on HTTP ${status}: ${check.out}`);
            assert(refused.includes('https://api.github.com/'),'Host update check never reached the refused API');
        }
        checkpoint('host update check follows the channel when GitHub refuses API requests');
    }
    if(mode==='core' && p.config.image===ubuntuImage){
        exec(p,'source /etc/os-release; [[ "$ID" == ubuntu && "$VERSION_ID" == 26.04 ]]');
        const identity=exec(p,'sha256sum "$T3CODE_HOME/userdata/environment-id"').out;
        const container=manifest.containers.find(item=>item.project===p.directory);
        assert(container,'Missing disposable Ubuntu test container');
        run('docker',['restart','--timeout','30',container.id]);
        waitUntilReady(p);
        assert(exec(p,'sha256sum "$T3CODE_HOME/userdata/environment-id"').out===identity,'Server identity changed on restart');
        checkTelemetryDefaults(p);
        exec(p,'set -euo pipefail; [[ ! -e "$T3CODE_HOME/userdata/anonymous-id" ]]; t3 connect status --json | jq -e ".publishAgentActivity == false and .desired == false and .linked == false"');
        checkpoint('Ubuntu 26.04 restart preserves identity and telemetry defaults, with activity publishing off on fresh state');
    }
    if(mode==='node-java'){
        exec(p,'[[ "$(id -un)" == builder && "$HOME" == /customHome ]]; node --version | grep "^v20\\."; java --version | grep "^openjdk 25"');
        checkpoint('Node 20 and Java 25 coexist with T3 under a custom user/home');return;
    }
    if(mode==='docker'){
        exec(p,'for attempt in {1..60}; do if timeout 10 docker info >/dev/null 2>&1; then exit 0; fi; sleep 1; done; exit 1');
        checkpoint('Docker-in-Docker entrypoint composition and non-root engine access');return;
    }
    if(mode==='uid'){
        exec(p,'mkdir -p "$T3CODE_HOME/userdata"; printf saved > "$T3CODE_HOME/userdata/uid-test"; printf saved > "$HOME/uid-test"');
        p.config.build.args.TEST_UID='2345';fs.writeFileSync(path.join(p.directory,'.devcontainer','devcontainer.json'),JSON.stringify(p.config,null,2)+'\n');
        up(p,true);
        exec(p,'[[ "$(id -u)" == 2345 && "$(cat "$HOME/uid-test")" == saved && "$(cat "$T3CODE_HOME/userdata/uid-test")" == saved ]]; [[ "$(stat -c %u "$HOME/uid-test")" == 2345 && "$(stat -c %u "$T3CODE_HOME/userdata/uid-test")" == 2345 ]]; [[ "$(stat -c %u /home/vscode)" == 1000 ]]');
        checkpoint('persistent custom home and T3 state survive UID changes without changing another user home');return;
    }
    exec(p,'if command -v node || command -v npm; then exit 1; fi');
    if(mode==='contracts'){
        assert(status.configuredVersion==='0.1.18'&&status.receipt.version==='0.1.18','Startup ignored the configured pin');
        run('node',[path.join(repo,'scripts/update.mjs'),p.directory,'--check'],{stream:true});
        exec(p,'sudo apt-get update >/dev/null && sudo apt-get install -y --no-install-recommends gcc >/dev/null');
        // Reapply the image installer with a changed pin, then repeat it to verify reuse.
        const source=path.join(p.directory,'.devcontainer','features','t3-code-server');
        fs.cpSync(source,path.join(p.directory,'workspace','feature'),{recursive:true});
        exec(p,'cd /workspace/feature; _REMOTE_USER=vscode USER=automatic VERSION=0.1.18 AUTOUPDATE=false REPAIRHOMEOWNERSHIP=true bash install.sh; first=$(cat /usr/local/share/t3-code/fallback); receipt=$(sha256sum "$(dirname "$first")/.install-receipt.json"); _REMOTE_USER=vscode USER=automatic VERSION=0.1.18 AUTOUPDATE=false REPAIRHOMEOWNERSHIP=true bash install.sh; [[ "$(cat /usr/local/share/t3-code/fallback)" == "$first" && "$(sha256sum "$(dirname "$first")/.install-receipt.json")" == "$receipt" ]]',{root:true});
        checkpoint('verified build-time reuse preserves the installation receipt');
        exec(p,'bash /workspace/tests/preparation-timeout.sh');checkpoint('preparation deadline preserves server/state and records a deferred result');
        exec(p,'bash /usr/local/share/t3-code/runtime-update.sh nightly');
        const updated=JSON.parse(exec(p,'t3-code-status --json').out);
        assert(updated.receipt.version!=='0.1.18'&&updated.lastUpdate.status==='updated','Changed-version update did not activate');
        checkTelemetryDefaults(p);
        // Populate the rollback fixture from the verified image. A stable T3
        // cannot necessarily open a database already migrated by a nightly.
        exec(p,'cp -a "$(dirname "$(cat /usr/local/share/t3-code/fallback)")" "$T3CODE_HOME/runtime/versions/0.1.18"');
        exec(p,'bash /workspace/tests/update-failure-stress.sh 0.1.18');checkpoint('changed-version update, cache corruption rejection and deterministic post-activation rollback');
        exec(p,'bash /workspace/tests/prune.sh');checkpoint('retention protects active/rollback/runtime recovery, live browsers, unknown data and worktrees');
        exec(p,'bash /workspace/tests/lifecycle.sh 0.1.18');checkpoint('manual start and stop follow a running startup, and interrupted updates are rolled back');
        // Exercise both ways to restore the pin with the pre-upgrade data.
        // Leave the nightly data intact in this disposable volume.
        const restoreStableData = name => exec(p,`set -euo pipefail
            t3-code-stop
            cd "$T3CODE_HOME"
            mv userdata userdata-${name}
            if [[ ! -d stable-data ]]; then cp -a runtime/backups/before-${updated.receipt.version}-*/userdata stable-data; fi
            cp -a stable-data userdata`);
        restoreStableData('nightly');
        run('node',[path.join(repo,'scripts/update.mjs'),p.directory],{stream:true});
        const pinned=JSON.parse(exec(p,'t3-code-status --json').out);assert(pinned.receipt.version==='0.1.18','Host updater ignored configured pin');
        checkpoint('host updater applies the configured exact version without rebuilding');
        run('node',[path.join(repo,'scripts/update.mjs'),p.directory,'--version',updated.receipt.version],{stream:true});
        restoreStableData('nightly-again');
        exec(p,'sed -i "s/^T3_AUTO_UPDATE=.*/T3_AUTO_UPDATE=false/" /etc/t3-code.env; bash /usr/local/share/t3-code/container-startup.sh',{root:true});
        assert(JSON.parse(exec(p,'t3-code-status --json').out).receipt.version==='0.1.18','Startup failed to reconcile the exact pin with automatic channel updates disabled');
        checkpoint('exact pin is restored at startup even when automatic channel updates are disabled');
    }
}
try{await main();manifest.status='passed';}
catch(error){manifest.status='failed';manifest.error=error.message;console.error(error.stack);process.exitCode=1;}
finally{try{cleanup();}catch(error){manifest.cleanupError=error.message;save();console.error(error);process.exitCode=1;}console.log(`Evidence: ${manifestPath}`);}
