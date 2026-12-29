// Independent test client. Credentials, SAS and recovery secrets stay on pipes.
import readline from 'node:readline';
const sdkRoot = new URL('../.tools/matrix-js-interop/node_modules/matrix-js-sdk/lib/', import.meta.url);
const {logger} = await import(new URL('logger.js', sdkRoot));
logger.setLevel('silent');
const {createClient} = await import(new URL('index.js', sdkRoot));
const quiet = {trace(){},debug(){},info(){},warn(){},error(){},getChild(){return this;}};
let client, crypto, request, verifier, sas, verifyResult, verifyError;
let storedKey;
let rtc, rtcKeys=[];
const mediaFixtures = new Map();
const wait = async (predicate, seconds=60) => {
  const until = Date.now()+seconds*1000;
  while(Date.now()<until){ const result=await predicate(); if(result) return result; await new Promise(r=>setTimeout(r,100)); }
  throw Error('Test stage timed out');
};
async function command(a){
  switch(a.op){
  case 'login': {
    if (!a.server.startsWith('http://127.0.0.1:')) throw Error('Loopback only');
    const response=await fetch(a.server+'/_matrix/client/v3/login',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({type:'m.login.password',identifier:{type:'m.id.user',user:a.user},password:a.password,initial_device_display_name:'Independent Matrix JS test'})});
    const login=await response.json();
    if(!response.ok) throw Error('Login failed');
    client=createClient({baseUrl:a.server,accessToken:login.access_token,userId:login.user_id,deviceId:login.device_id,logger:quiet,cryptoCallbacks:{getSecretStorageKey:async({keys})=>storedKey&&keys[storedKey[0]]?storedKey:null,cacheSecretStorageKey:(id,info,key)=>{storedKey=[id,key];}}});
    await client.initRustCrypto({useIndexedDB:false});crypto=client.getCrypto();
    await client.startClient({initialSyncLimit:30});
    await wait(()=>client.getSyncState()==='PREPARED'||client.getSyncState()==='SYNCING');
    return {user:login.user_id,device:login.device_id};
  }
  case 'bootstrap': {
    await crypto.bootstrapCrossSigning({authUploadDeviceSigningKeys:async(makeRequest)=>makeRequest({type:'m.login.password',identifier:{type:'m.id.user',user:client.getUserId()},password:a.password})});
    const key=await crypto.createRecoveryKeyFromPassphrase(a.passphrase);
    await crypto.bootstrapSecretStorage({createSecretStorageKey:async()=>key,setupNewSecretStorage:true,setupNewKeyBackup:true});
    return true;
  }
  case 'space_fixture': { const child=await client.createRoom({name:'Joined space child'}); const space=await client.createRoom({name:'Joined space',creation_content:{type:'m.space'},initial_state:[{type:'m.space.child',state_key:child.room_id,content:{via:['bloat.local']}}]});return {space:space.room_id,child:child.room_id}; }
  case 'create_room': return (await client.createRoom({name:a.name,initial_state:a.encrypted===false?[]:[{type:'m.room.encryption',state_key:'',content:{algorithm:'m.megolm.v1.aes-sha2'}}]})).room_id;
  case 'invite': await client.invite(a.room,a.user);return true;
  case 'join_room': await client.joinRoom(a.room);return true;
  case 'media_prepare': {
    const {Attachment}=await import(new URL('../.tools/matrix-js-interop/node_modules/@matrix-org/matrix-sdk-crypto-wasm/node.mjs',import.meta.url));
    const encrypted=Attachment.encrypt(Uint8Array.from(a.bytes));
    try {
      const info=JSON.parse(encrypted.mediaEncryptionInfo);
      const uploaded=await client.uploadContent(encrypted.encryptedData,{type:'application/octet-stream',name:a.name});
      mediaFixtures.set(a.label,{msgtype:'m.file',body:a.name,file:{...info,url:uploaded.content_uri},info:{mimetype:'application/octet-stream',size:a.bytes.length}});
    } finally { encrypted.free(); }
    return true;
  }
  case 'media_image': {
    // An encrypted m.image read from a fixture file, as phones send photos.
    const {readFile}=await import('node:fs/promises');
    const {Attachment}=await import(new URL('../.tools/matrix-js-interop/node_modules/@matrix-org/matrix-sdk-crypto-wasm/node.mjs',import.meta.url));
    const bytes=new Uint8Array(await readFile(a.path));
    const encrypted=Attachment.encrypt(bytes);
    try {
      const info=JSON.parse(encrypted.mediaEncryptionInfo);
      const uploaded=await client.uploadContent(encrypted.encryptedData,{type:'application/octet-stream',name:a.name});
      mediaFixtures.set(a.label,{msgtype:'m.image',body:a.name,file:{...info,url:uploaded.content_uri},info:{mimetype:a.mimetype??'image/jpeg',size:bytes.length,w:a.w,h:a.h}});
    } finally { encrypted.free(); }
    return bytes.length;
  }
  case 'media_variant': {
    const original=mediaFixtures.get(a.source);if(!original)throw Error('Unknown media fixture');
    const content=structuredClone(original);
    if(a.kind==='hash')content.file.hashes.sha256='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    else if(a.kind==='iv'||a.kind==='key'){
      const value=Buffer.from(a.kind==='iv'?content.file.iv:content.file.key.k,a.kind==='iv'?'base64':'base64url');
      value[0]^=1;
      if(a.kind==='iv')content.file.iv=value.toString('base64').replace(/=+$/,'');
      else content.file.key.k=value.toString('base64url');
    }else throw Error('Unknown media variant');
    mediaFixtures.set(a.label,content);return true;
  }
  case 'media_send': {
    const content=mediaFixtures.get(a.label);if(!content)throw Error('Unknown media fixture');
    await wait(()=>client.getRoom(a.room)?.currentState.getStateEvents('m.room.encryption',''));
    return (await client.sendMessage(a.room,content)).event_id;
  }
  case 'media_edit': {
    const content=mediaFixtures.get(a.label);if(!content)throw Error('Unknown media fixture');
    await wait(()=>client.getRoom(a.room)?.currentState.getStateEvents('m.room.encryption',''));
    return (await client.sendMessage(a.room,{...content,'m.new_content':content,'m.relates_to':{rel_type:'m.replace',event_id:a.original}})).event_id;
  }
  case 'redact': await client.redactEvent(a.room,a.event);return true;
  case 'event_encrypted': return (await client.fetchRoomEvent(a.room,a.event)).type==='m.room.encrypted';
  case 'send': await wait(()=>client.getRoom(a.room)?.currentState.getStateEvents('m.room.encryption',''));await client.sendTextMessage(a.room,a.body);return true;
  case 'send_many': {
    if(!Number.isInteger(a.count)||a.count<1||a.count>150)throw Error('Bounded fixture count required');
    await wait(()=>client.getRoom(a.room)?.currentState.getStateEvents('m.room.encryption',''));
    for(let i=0;i<a.count;i++)await client.sendTextMessage(a.room,'Media history gap '+i);
    return true;
  }
  case 'backup_ready': {
    const version=await crypto.getActiveSessionBackupVersion();
    if(!version)return false;
    const backup=await client.http.authedRequest('GET','/room_keys/keys',{version},undefined,{prefix:'/_matrix/client/v3'});
    return Object.keys(backup.rooms?.[a.room]?.sessions??{}).length>0;
  }
  case 'messages': {
    const events=client.getRoom(a.room)?.getLiveTimeline().getEvents()??[];
    await Promise.all(events.map(event=>client.decryptEventIfNeeded(event).catch(()=>{})));
    return events.filter(event=>event.getType()==='m.room.message').map(event=>({body:event.getContent().body}));
  }
  case 'device_trust': {
    await crypto.getUserDeviceInfo([a.user],true);
    const status=await crypto.getDeviceVerificationStatus(a.user,a.device);
    return {known:!!status,signed_by_owner:!!status?.signedByOwner,cross_verified:!!status?.crossSigningVerified,verified:status?.isVerified()??false};
  }
  case 'verify': request=await crypto.requestDeviceVerification(client.getUserId(),a.device);return true;
  case 'verification_state': {
    if(!verifier && request?.verifier){verifier=request.verifier; verifier.on('show_sas',value=>{sas=value;});verifier.verify().then(()=>verifyResult=true).catch(()=>verifyError=true);}
    return {phase:request?.phase,decimals:sas?.sas.decimal??[],done:!!verifyResult,error:!!verifyError};
  }
  case 'confirm': if(!sas)throw Error('SAS unavailable');await sas.confirm();return true;
  case 'rtc_join': {
    // A MatrixRTC room call as Element Call joins it: matrix-js-sdk's own
    // membership and to-device key management, with a livekit_service_url
    // transport.
    const room=await wait(()=>client.getRoom(a.room));
    rtc=client.matrixRTC.getRoomSession(room);
    rtcKeys=[];
    rtc.on('encryption_key_changed',(key,index,membership,identity)=>rtcKeys.push({identity,index,key:Buffer.from(key).toString('base64')}));
    const identity=`${client.getUserId()}:${client.getDeviceId()}`;
    rtc.join({userId:client.getUserId(),deviceId:client.getDeviceId(),memberId:identity},[{type:'livekit',livekit_service_url:a.service,livekit_alias:a.room}],{manageMediaKeys:true,callIntent:'audio'});
    await wait(()=>rtc.isJoined());
    return {identity};
  }
  case 'rtc_members': return (rtc?.memberships??[]).map(m=>({user:m.sender??m.userId,device:m.deviceId}));
  case 'rtc_keys': return rtcKeys;
  case 'rtc_leave': return await rtc.leave(5000);
  case 'stop': client?.stopClient();return true;
  default: throw Error('Unknown operation');
  }
}
const input=readline.createInterface({input:process.stdin,terminal:false});
for await(const line of input){let a;try {a=JSON.parse(line);const result=await command(a);process.stdout.write(JSON.stringify({id:a.id,result})+'\n');} catch(e){process.stdout.write(JSON.stringify({id:a?.id,error:'Independent Matrix client operation failed: '+a?.op})+'\n');}if(a?.op==='stop')break;}
client?.stopClient();process.exit(0);
