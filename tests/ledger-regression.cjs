const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const html=fs.readFileSync(path.join(__dirname,'../ji-gong-zi/ji-gong-zi/App__UI_v7.html'),'utf8');
const script=html.match(/<script>([\s\S]*?)<\/script>/)[1];
let passed=0;
function test(name,fn){fn();passed++;console.log('PASS '+name)}
function setup(data,fail=false){
  const nodes=Object.create(null),other=Object.create(null),warnings=[],messages=[];
  let stored=data===undefined?null:JSON.stringify(data);
  const document={getElementById(id){return nodes[id]??={innerHTML:'',textContent:'',style:{},offsetWidth:0,querySelector(){return null}}},addEventListener(){}};
  const localStorage={getItem(k){return k==='ktv-wage-v1'?stored:other[k]??null},setItem(k,v){if(fail)throw Error('quota');if(k==='ktv-wage-v1')stored=v;else other[k]=v}};
  const window={alert:x=>warnings.push(x),confirm:()=>true,webkit:{messageHandlers:{backup:{postMessage:x=>messages.push(x)}}}};
  const ctx=vm.createContext({document,localStorage,window,navigator:{},console});
  const a=vm.runInContext(script+'\n({get S(){return S},get loadFailed(){return loadFailed},fix,legacy,shift,calc,pd,pd2,pk,batches,save,qa,fa,sset,getBackupJSON,getExportJSON,setAutoBackupStatus,backupAction,vToday,vBook,vPay,vSet,openEd,nightType,sv,validDate,esc})',ctx);
  return {a,other,warnings,messages,stored:()=>stored};
}
const old={v:1,settings:{mode:'ten',roomPrice:80,basePay:30,attendanceBonus:500},records:{
 '2026-11-21':{duty:true,pm:2,pmHosted:1,eveMode:'down',other:[{name:'奖金',amount:35}],roomPrice:80,basePay:30,tipCash:10,tipWx:20,note:'<img onerror=x>'},
 '2026-12-01':{eveMode:'down',downPay:100,roomPrice:80,basePay:30},
 '2026-12-03':{duty:true,pm:0,eveMode:'fruit',roomPrice:80,basePay:30},
 '2026-12-04':{eveMode:'rest',roomPrice:80,basePay:30},
 '2026-12-21':{eveMode:'rooms',eve:2,hosted:2,roomPrice:80,basePay:30}
},attendance:{'2026-11':500,'2026-12':0}};
const z=setup(old),a=z.a;
test('shipping v1 migration',()=>assert.equal(Object.keys(a.S.records).length,5));
test('historical downstairs 120 + hosted + other',()=>assert.equal(a.calc(a.S.records['2026-11-21']).wage,285));
test('new downstairs 100',()=>assert.equal(a.calc(a.S.records['2026-12-01']).wage,100));
test('fruit shift separately payable',()=>{let c=a.calc(a.S.records['2026-12-03']);assert.equal(c.fruit,120);assert.equal(c.wage,30)});
test('rest not attendance',()=>assert.equal(a.calc(a.S.records['2026-12-04']).work,false));
test('hosted only one room at 50, 1 room full rate, empty shift base',()=>{assert.equal(a.shift(2,2,40,30),90);assert.equal(a.shift(1,1,80,30),80);assert.equal(a.shift(0,0,80,30),30)});
test('tips excluded',()=>assert.equal(a.calc(a.S.records['2026-11-21']).tip,30));
test('ten-day dates and year rollover',()=>{assert.equal(a.pd('2026-11-21'),'2027-01-03');assert.equal(a.pd('2026-12-21'),'2027-02-03');assert.equal(a.pd('2026-12-10'),'2026-12-13');assert.equal(a.pd('2026-12-11'),'2026-12-23');assert.equal(a.pd('2026-12-20'),'2026-12-23')});
test('fruit year rollover',()=>assert.equal(a.pd2('2026-12-03'),'2027年1月3日'));
test('zero full attendance stays enabled',()=>assert.equal(a.batches().find(b=>b.ym==='2026-12'&&b.last).hasFull,true));
test('full attendance counted once',()=>assert.equal(a.batches().find(b=>b.ym==='2026-11'&&b.last).wage,785));
test('export remains old schema',()=>{const e=JSON.parse(a.getBackupJSON());assert.equal(e.records['2026-11-21'].downPay,120);assert.equal(e.settings.roomPrice,80)});
test('draft schema migration',()=>{const d=a.fix({v:1,settings:{price:90,min:20,full:0},records:{'2026-12-01':{aft:{on:true,n:1,t:0},night:{type:'rooms',n:2,t:1},price:90,min:20,others:[]}}});assert.equal(a.calc(d.records['2026-12-01']).wage,230);assert.equal(a.legacy(d).records['2026-12-01'].roomPrice,90)});
test('saved rates immutable',()=>{a.sset('price','90');assert.equal(a.S.records['2026-12-21'].price,80)});
test('monthly regrouping',()=>{a.sset('mode','month');assert.equal(a.pd('2026-12-21'),'2027-01-03');assert.equal(a.batches().find(b=>b.ym==='2026-12').wage,260)});
test('native status escaped',()=>{a.setAutoBackupStatus('<bad>');assert(a.vSet().includes('&lt;bad&gt;'));assert(!a.vSet().includes('<bad>'))});
test('native messages',()=>{for(const m of ['pickLocation','backupNow','exportBackup'])a.backupAction(m);assert.deepEqual(z.messages,['pickLocation','backupNow','exportBackup'])});
test('all four views render',()=>{assert(a.vToday().includes('本期'));assert(a.vBook().includes('日历'));assert(a.vPay().includes('全勤'));assert(a.vSet().includes('立即备份'))});
test('fresh ledger cannot overwrite external backup',()=>{const n=setup().a;assert.equal(n.getBackupJSON(),'');assert.equal(JSON.parse(n.getExportJSON()).v,1)});
test('new downstairs preview and save agree',()=>{const n=setup().a;n.openEd('2026-12-02');n.nightType('down');n.sv();assert.equal(n.S.records['2026-12-02'].night.downPay,100)});
test('corrupt storage blocks writes and backup',()=>{const n=setup({v:1,records:{'2026-02-31':{duty:true}}}).a;assert(n.loadFailed);assert.equal(n.getBackupJSON(),'');assert.equal(n.save(n.S),false)});
test('storage quota rollback',()=>{const n=setup(old,true).a;assert.equal(n.save({...n.S,settings:{...n.S.settings,price:200}}),false);assert.equal(n.S.settings.price,80)});
test('zero defaults retained',()=>{const n=setup({v:1,settings:{mode:'ten',roomPrice:0,basePay:0,attendanceBonus:0},records:{}}).a;assert.equal(n.S.settings.price,0);assert.equal(n.S.settings.min,0)});
test('destructive edit keeps previous snapshot',()=>{assert(a.save(a.S,{protect:true}));assert(z.other['ktv-wage-v1-previous'])});
test('strict dates',()=>{assert(a.validDate('2024-02-29'));assert(!a.validDate('2026-02-29'));assert(!a.validDate('2026-13-01'))});
test('invalid import is rejected',()=>{for(const data of [{v:2,records:{}},{v:1,records:{'2026-12-01':{eveMode:'rooms',eve:21}}},{v:1,records:{'2026-12-01':{eveMode:'bad'}}},{v:1,settings:{mode:'bad'},records:{}}])assert.throws(()=>a.fix(data))});
console.log(passed+' regression checks passed. Native UIKit and real WKWebView still require device testing.');
