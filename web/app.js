'use strict';
const $ = s => document.querySelector(s);
const root = $('#app');
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const won = n => Number(n).toLocaleString('ko-KR')+'원';
const categories = ['한식','일식','양식','중식','카페'];
const regions = ['종로','강남','성수','홍대','여의도','기타'];
const photos = {'한식':'korean','일식':'japanese','양식':'western','중식':'chinese','카페':'cafe'};
let config, me=null, token=sessionStorage.getItem('sd_token')||'', renderId=0, noticeTimer;
const has = group => !!me?.groups?.includes(group);
function notify(s){const n=$('#notice');n.textContent=s;n.hidden=false;clearTimeout(noticeTimer);noticeTimer=setTimeout(()=>n.hidden=true,4500);}
async function api(path, options={}){
  if(config?.read_only && !['GET','HEAD','OPTIONS'].includes((options.method||'GET').toUpperCase())){
    throw new Error('현재 조회만 가능합니다. 복구 후 다시 시도해 주세요.');
  }
  const headers={'Accept':'application/json',...(options.body && !(options.body instanceof FormData)?{'Content-Type':'application/json'}:{}),...(token?{'Authorization':'Bearer '+token}:{})};
  const res=await fetch('/api'+path,{...options,headers});
  const data=await res.json().catch(()=>({}));
  if(!res.ok){if(res.status===401&&token){token='';sessionStorage.removeItem('sd_token');me=null;nav();}throw new Error(data.error||`요청 실패 (${res.status})`);}
  return data;
}
const post=(path,data)=>api(path,{method:'POST',body:JSON.stringify(data)});
const b64 = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes))).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
async function login(){
  const verifier=b64(crypto.getRandomValues(new Uint8Array(48))), state=b64(crypto.getRandomValues(new Uint8Array(32)));
  const challenge=b64(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier)));
  sessionStorage.setItem('sd_pkce',JSON.stringify({verifier,state,returnHash:location.hash||'#home'}));
  const q=new URLSearchParams({response_type:'code',client_id:config.client_id,redirect_uri:location.origin+'/',scope:'openid email profile',state,code_challenge:challenge,code_challenge_method:'S256'});
  location.assign(config.cognito_domain+'/oauth2/authorize?'+q);
}
async function callback(){
  const q=new URLSearchParams(location.search);
  if(!q.has('code')&&!q.has('error'))return;
  let pending;try{pending=JSON.parse(sessionStorage.getItem('sd_pkce')||'null');}catch{}
  sessionStorage.removeItem('sd_pkce');history.replaceState(null,'','/'+(pending?.returnHash||'#home'));
  if(q.has('error')||!pending||q.get('state')!==pending.state)throw new Error('로그인 요청을 검증하지 못했습니다. 다시 로그인하세요.');
  const body=new URLSearchParams({grant_type:'authorization_code',client_id:config.client_id,code:q.get('code'),redirect_uri:location.origin+'/',code_verifier:pending.verifier});
  const res=await fetch(config.cognito_domain+'/oauth2/token',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body});
  const data=await res.json();if(!res.ok||!data.access_token)throw new Error('Cognito 토큰 발급 실패');
  token=data.access_token;sessionStorage.setItem('sd_token',token);
}
function logout(){token='';me=null;sessionStorage.removeItem('sd_token');sessionStorage.removeItem('sd_pkce');if(!config.demo){location.assign(config.cognito_domain+'/logout?'+new URLSearchParams({client_id:config.client_id,logout_uri:location.origin+'/'}));return;}location.hash='#home';nav();render();}
function nav(){
  $('#navigation').innerHTML=`<a href="#home">식당 찾기</a>${has('MEMBER')?'<a href="#my">내 예약</a>':''}${has('OWNER')?'<a href="#owner">사업자 센터</a>':''}${has('ADMIN')?'<a href="#admin">관리자 센터</a>':''}`;
  $('#account').innerHTML=me?`<span class="tag">${esc(me.groups.join(' · ')||'권한 미배정')}</span><button class="btn secondary small" id="logout">로그아웃</button>`:config?.demo?'<select id="demo-role" aria-label="데모 계정"><option value="">데모 로그인</option><option value="demo-member">일반회원</option><option value="demo-owner">식당사업자 (등록 완료)</option><option value="demo-new-owner">식당사업자 (미등록)</option><option value="demo-admin">관리자</option></select>':'<button class="btn small" id="login">로그인 / 회원가입</button>';
  $('#logout')?.addEventListener('click',logout);$('#login')?.addEventListener('click',()=>login().catch(e=>notify(e.message)));
  $('#demo-role')?.addEventListener('change',async e=>{if(!e.target.value)return;token=e.target.value;sessionStorage.setItem('sd_token',token);try{me=await api('/me');nav();render();}catch(err){notify(err.message);}});
}
const options=(arr, selected='')=>arr.map(v=>`<option ${v===selected?'selected':''}>${esc(v)}</option>`).join('');
const image=r=>r.image_url||`/assets/${photos[r.category]||'korean'}.svg`;
const empty=s=>`<div class="empty">${esc(s)}</div>`;
const page=(title,desc)=>`<div class="page-head"><div class="shell"><a class="back" href="#home">← 식당 찾기</a><h1>${title}</h1><p>${desc}</p></div></div>`;
const statusText={PENDING:'승인 대기',APPROVED:'예약 승인',CANCELLED:'예약 취소'};
function dateKST(){return new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Seoul',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());}
function restaurantCard(r){return `<article class="restaurant"><a href="#restaurant/${r.id}" aria-label="${esc(r.name)} 상세"><img src="${esc(image(r))}" alt="${esc(r.name)} 대표 음식"></a><div class="restaurant-content"><span class="category">${esc(r.region)} · ${esc(r.category)}</span><h3><a href="#restaurant/${r.id}">${esc(r.name)}</a></h3><p>${esc(r.description)}</p><small class="muted">${esc(r.address)}</small></div><div class="restaurant-side"><span class="price">${won(r.min_price)}~</span><a class="btn" href="#restaurant/${r.id}">메뉴 · 예약 →</a></div></article>`;}
async function home(params,id){
  const q=new URLSearchParams(params);const region=q.get('region')||'', category=q.get('category')||'', word=q.get('q')||'';
  root.innerHTML=`<section class="hero"><div class="shell"><div class="eyebrow">SOL DINING · 솔다이닝</div><h1>특별한 식사를<br>만나는 순간</h1><p>가까운 맛집을 찾고, 원하는 메뉴와 시간을 예약하세요.</p><form id="search" class="search"><label>지역<select name="region"><option value="">전체 지역</option>${options(regions,region)}</select></label><label>음식 종류<select name="category"><option value="">전체 종류</option>${options(categories,category)}</select></label><label class="query">검색어<input name="q" placeholder="식당 이름, 지역, 메뉴 종류" maxlength="100" value="${esc(word)}"></label><button class="btn">맛집 검색</button></form></div></section><section class="shell section"><div class="section-title"><h2>어떤 음식이 생각나세요?</h2><small>카테고리로 찾기</small></div><div class="chips">${['',...categories].map(c=>{const p=new URLSearchParams(q);if(c)p.set('category',c);else p.delete('category');return `<a class="chip ${c===category?'active':''}" href="#home?${esc(p.toString())}">${esc(c||'전체')}</a>`;}).join('')}</div><div class="section-title"><h2>추천 식당</h2><small id="count">검색 중…</small></div><div id="results" class="list"></div></section>`;
  $('#search').addEventListener('submit',e=>{e.preventDefault();const p=new URLSearchParams(new FormData(e.target));location.hash='#home?'+p;});
  const rows=await api('/restaurants?'+q);if(id!==renderId)return;$('#count').textContent=`${rows.length}개 식당`;$('#results').innerHTML=rows.length?rows.map(restaurantCard).join(''):empty('검색 조건에 맞는 식당이 없습니다.');
}
async function detail(rid,id){
  const r=await api('/restaurants/'+rid);if(id!==renderId)return;
  const slots=Array.from({length:22},(_,i)=>`${String(11+Math.floor(i/2)).padStart(2,'0')}:${i%2?'30':'00'}`);
  root.innerHTML=page(esc(r.name),esc(r.region+' · '+r.category+' · '+r.address))+`<div class="shell section columns"><section><div class="panel"><img class="detail-image" src="${esc(image(r))}" alt="${esc(r.name)} 대표 음식"><h2>${esc(r.name)}</h2><p>${esc(r.description)}</p></div><div class="panel"><h2>01. 메뉴 및 코스 선택</h2><form id="menus">${r.menus.map((m,i)=>`<label class="menu-option"><input type="radio" name="menu" value="${m.id}" ${i===0?'checked':''}>${m.image_url?`<img class="menu-photo" src="${esc(m.image_url)}" alt="${esc(m.name)}">`:``}<div><strong>${esc(m.name)}</strong><p>${esc(m.description)}</p></div><strong>${won(m.price)}</strong></label>`).join('')}</form><p class="hint">표시 가격은 1인 기준입니다. 실제 결제 기능은 제공하지 않습니다.</p></div></section><aside class="panel"><h2>02. 예약 정보</h2><form id="booking" class="stack"><label class="field">방문 날짜<input type="date" name="visit_date" min="${dateKST()}" value="${dateKST()}" required></label><label class="field">방문 시간 (한국 시간)<select name="visit_time">${options(slots,'18:00')}</select></label><label class="field">방문 인원<select name="guests">${Array.from({length:12},(_,i)=>`<option value="${i+1}" ${i===1?'selected':''}>${i+1}명</option>`).join('')}</select></label><div class="total">예상 합계<strong id="total"></strong></div><button class="btn full" ${!r.menus.length?'disabled':''}>${has('MEMBER')?'예약 신청':!me?'로그인 후 예약':'일반회원 권한 필요'}</button><p class="hint">예약 신청 후 사업자가 승인하면 확정됩니다.</p></form></aside></div>`;
  const update=()=>{const m=r.menus.find(m=>m.id===Number($('input[name=menu]:checked')?.value));$('#total').textContent=won((m?.price||0)*Number($('#booking [name=guests]').value));};update();$('#menus').addEventListener('change',update);$('#booking').addEventListener('change',update);
  $('#booking').addEventListener('submit',async e=>{e.preventDefault();if(!me){if(config.demo){notify('상단에서 일반회원으로 로그인하세요.');return;}try{await login();}catch(err){notify(err.message);}return;}if(!has('MEMBER'))return notify('MEMBER 그룹만 예약할 수 있습니다.');const form=e.currentTarget, btn=form.querySelector('button');btn.disabled=true;try{const d=Object.fromEntries(new FormData(form));await post('/reservations',{restaurant_id:r.id,menu_id:Number($('input[name=menu]:checked').value),visit_date:d.visit_date,visit_time:d.visit_time,guests:Number(d.guests)});notify('예약 신청이 완료되었습니다.');location.hash='#my';}catch(err){notify(err.message);}finally{btn.disabled=false;}});
}
function bookingRow(r,owner){return `<div class="booking-row"><div><span class="tag ${r.status.toLowerCase()}">${statusText[r.status]}</span><h3>${esc(r.restaurant)} <small class="muted">#${r.id}</small></h3><p>${esc(r.visit_date)} ${esc(r.visit_time)} · ${r.guests}명 · ${esc(r.menu)}</p><p>예상 금액 ${won(r.total)}</p></div><div class="actions">${owner&&r.status==='PENDING'?`<button class="btn small" data-id="${r.id}" data-status="APPROVED">승인</button>`:''}${r.status!=='CANCELLED'?`<button class="btn danger small" data-id="${r.id}" data-status="CANCELLED">취소</button>`:''}</div></div>`;}
function bindStatus(owner){root.querySelectorAll('[data-status]').forEach(b=>b.addEventListener('click',async()=>{if(!confirm(b.dataset.status==='CANCELLED'?'예약을 취소하시겠습니까?':'예약을 승인하시겠습니까?'))return;b.disabled=true;try{await post(owner?`/owner/reservations/${b.dataset.id}/status`:`/reservations/${b.dataset.id}/cancel`,owner?{status:b.dataset.status}:{});notify('예약 상태가 변경되었습니다.');render();}catch(e){notify(e.message);b.disabled=false;}}));}
async function my(id){if(!has('MEMBER'))return denied('MEMBER');const rows=await api('/reservations/me');if(id!==renderId)return;root.innerHTML=page('내 예약 관리','신청한 예약의 진행 상태를 확인하고 취소할 수 있습니다.')+`<div class="shell section"><div class="stats">${['PENDING','APPROVED','CANCELLED'].map(s=>`<div class="stat"><span class="muted">${statusText[s]}</span><strong>${rows.filter(r=>r.status===s).length}</strong></div>`).join('')}</div><div class="panel"><h2>예약 내역</h2>${rows.length?rows.map(r=>bookingRow(r,false)).join(''):empty('아직 예약 내역이 없습니다.')}</div></div>`;bindStatus(false);}
function menuEdit(){return `<div class="menu-edit"><div class="form-grid"><label class="field">음식명<input name="menu-name" required maxlength="100" placeholder="예: 시그니처 스테이크"></label><label class="field">1인 가격 (원)<input name="menu-price" type="number" min="0" max="10000000" required placeholder="29000"></label></div><label class="field">음식 설명<input name="menu-desc" maxlength="300" placeholder="메뉴 소개 (선택)"></label><label class="field">음식 사진 (필수)<input name="menu-image" type="file" accept="image/jpeg,image/png,image/webp" required></label><img class="upload-preview" alt="선택한 음식 사진" hidden><p class="hint">JPG, PNG, WEBP · 파일당 최대 2MB</p><button class="btn secondary small remove-menu" type="button">메뉴 삭제</button></div>`;}
const registrationStatus={PENDING:'승인 대기',APPROVED:'식당 승인 완료',REJECTED:'등록 반려'};
async function owner(id){
  if(!has('OWNER'))return denied('OWNER');
  const [restaurants,registration]=await Promise.all([api('/owner/restaurants'),api('/owner/registration')]);if(id!==renderId)return;
  const heading=page('사업자 센터','솔다이닝과 함께 특별한 식사를 소개하세요.');
  if(restaurants.length){
    const rows=await api('/owner/reservations');if(id!==renderId)return;
    root.innerHTML=heading+`<div class="shell section"><div class="success-banner"><strong>식당 운영 중</strong><span>승인된 식당의 예약을 관리할 수 있습니다.</span></div><div class="stats">${['PENDING','APPROVED','CANCELLED'].map(s=>`<div class="stat"><span class="muted">${statusText[s]}</span><strong>${rows.filter(r=>r.status===s).length}</strong></div>`).join('')}</div><div class="columns"><section class="panel"><h2>예약 현황</h2>${rows.length?rows.map(r=>bookingRow(r,true)).join(''):empty('아직 예약 요청이 없습니다.')}</section><aside class="panel"><h2>내 식당 (${restaurants.length})</h2>${restaurants.map(r=>`<div class="owner-restaurant"><img src="${esc(image(r))}" alt="${esc(r.name)}"><h3>${esc(r.name)}</h3><p>${esc(r.region)} · ${esc(r.category)} · 메뉴 ${r.menus.length}개</p><a class="btn secondary small" href="#restaurant/${r.id}">식당 페이지 보기</a></div>`).join('')}</aside></div></div>`;
    bindStatus(true);return;
  }
  if(registration?.status==='PENDING'){
    root.innerHTML=heading+`<section class="shell section"><div class="panel registration-state"><span class="tag pending">승인 대기</span><h2>식당 등록 요청이 접수되었습니다.</h2><p>${esc(registration.name)} · ${esc(registration.region)} · 메뉴 ${registration.menus.length}개</p><p class="muted">관리자의 승인 후 식당이 공개되며 예약 관리 기능을 사용할 수 있습니다.</p><button id="refresh-registration" class="btn secondary">승인 상태 새로고침</button></div></section>`;
    $('#refresh-registration').onclick=()=>render();return;
  }
  root.innerHTML=heading+`<div class="shell section registration-layout"><div class="panel"><h2>식당 등록 신청</h2><p class="muted">식당과 음식 정보를 입력하면 관리자 검토를 거쳐 일반회원에게 공개됩니다.</p>${registration?.status==='REJECTED'?`<div class="review-rejected"><strong>이전 신청이 반려되었습니다.</strong><p>${esc(registration.reason)}</p><p>정보 및 사진을 다시 입력하여 신청하세요.</p></div>`:''}<form id="register" class="stack"><label class="field">식당명<input name="name" required maxlength="100" placeholder="식당 이름"></label><div class="form-grid"><label class="field">지역<select name="region">${options(regions)}</select></label><label class="field">음식 종류<select name="category">${options(categories)}</select></label></div><label class="field">주소<input name="address" required maxlength="200" placeholder="도로명 주소"></label><label class="field">식당 소개<textarea name="description" required maxlength="500" rows="3"></textarea></label><hr class="divider"><h2>음식 및 메뉴 등록</h2><div id="menu-edits" class="stack">${menuEdit()}</div><button id="add-menu" class="btn secondary full" type="button">+ 음식 추가 (최대 10개)</button><button type="submit" class="btn full">관리자에게 등록 요청 보내기</button></form></div><aside class="panel"><h2>입점 절차</h2><ol class="steps"><li>식당 및 음식 정보 입력</li><li>등록 요청 및 승인 대기</li><li>관리자 승인 · 사진 S3 저장</li><li>식당 공개 및 예약 관리</li></ol><p class="hint">한 사업자 계정당 식당 1개를 신규 등록할 수 있습니다.</p></aside></div>`;
  $('#add-menu').onclick=()=>{if(document.querySelectorAll('.menu-edit').length>=10)return notify('최대 10개 메뉴');$('#menu-edits').insertAdjacentHTML('beforeend',menuEdit());};
  $('#menu-edits').onclick=e=>{if(e.target.matches('.remove-menu')&&document.querySelectorAll('.menu-edit').length>1)e.target.closest('.menu-edit').remove();};
  $('#menu-edits').onchange=e=>{if(e.target.name!=='menu-image')return;const file=e.target.files[0],preview=e.target.closest('.menu-edit').querySelector('.upload-preview');preview.hidden=true;if(!file)return;if(file.size>2*1024*1024){e.target.value='';notify('사진은 파일당 최대 2MB입니다.');return;}const reader=new FileReader();reader.onload=()=>{if(!preview.isConnected)return;preview.src=reader.result;preview.hidden=false;};reader.readAsDataURL(file);};
  $('#register').onsubmit=async e=>{e.preventDefault();const f=e.currentTarget,d=Object.fromEntries(new FormData(f)),formData=new FormData();const menus=[...f.querySelectorAll('.menu-edit')].map((m,i)=>{formData.append('image_'+i,m.querySelector('[name=menu-image]').files[0]);return {name:m.querySelector('[name=menu-name]').value,price:Number(m.querySelector('[name=menu-price]').value),description:m.querySelector('[name=menu-desc]').value};});formData.append('payload',JSON.stringify({name:d.name,region:d.region,category:d.category,address:d.address,description:d.description,menus}));const btn=f.querySelector('button[type=submit]');btn.disabled=true;try{await api('/owner/restaurants',{method:'POST',body:formData});notify('등록 요청을 보냈습니다. 관리자 승인을 기다려주세요.');render();}catch(err){notify(err.message);btn.disabled=false;}};
}
async function admin(id,params){
  if(!has('ADMIN'))return denied('ADMIN');
  const q=new URLSearchParams(params),status=['PENDING','APPROVED','REJECTED'].includes(q.get('status'))?q.get('status'):'PENDING';
  const rows=await api('/admin/registrations?status='+status);if(id!==renderId)return;
  root.innerHTML=page('관리자 센터','식당 입점 신청과 음식 사진을 검토하고 승인 또는 반려합니다.')+`<section class="shell section"><div class="chips">${['PENDING','APPROVED','REJECTED'].map(s=>`<a class="chip ${s===status?'active':''}" href="#admin?status=${s}">${registrationStatus[s]}</a>`).join('')}</div><div class="columns admin-columns"><div class="panel"><h2>${registrationStatus[status]} (${rows.length})</h2>${rows.length?rows.map(r=>`<div class="booking-row"><div><h3>${esc(r.name)}</h3><p>${esc(r.region)} · ${esc(r.category)} · 음식 ${r.menus.length}개</p><p>${esc(r.created_at.slice(0,16).replace('T',' '))}</p></div><button class="btn secondary small review-open" data-request="${r.id}">검토하기</button></div>`).join(''):empty('해당 상태의 신청이 없습니다.')}</div><div class="panel" id="review-panel"><h2>식당 신청 상세</h2>${empty('검토할 식당을 선택하세요.')}</div></div></section>`;
  root.querySelectorAll('.review-open').forEach(b=>b.onclick=async()=>{try{const r=await api('/admin/registrations/'+b.dataset.request);if(id!==renderId)return;const panel=$('#review-panel');panel.innerHTML=`<span class="tag ${r.status.toLowerCase()}">${registrationStatus[r.status]}</span><h2>${esc(r.name)}</h2><p>${esc(r.region)} · ${esc(r.category)}</p><p>${esc(r.address)}</p><p>${esc(r.description)}</p><hr class="divider"><h2>등록 요청 음식</h2><div class="stack">${r.menus.map(m=>`<div class="review-menu">${m.preview?`<img src="${esc(m.preview)}" alt="${esc(m.name)} 사진">`:''}<div><strong>${esc(m.name)}</strong><p>${esc(m.description)}</p><strong>${won(m.price)}</strong></div></div>`).join('')}</div>${r.status==='PENDING'?`<hr class="divider"><p class="hint">승인하면 사진이 S3에 저장되고 정식 식당·메뉴 레코드가 생성됩니다.</p><label class="field">반려 사유 (반려할 경우 필수)<textarea id="reject-reason" maxlength="500" rows="3"></textarea></label><div class="actions review-actions"><button id="reject-request" class="btn danger">반려</button><button id="approve-request" class="btn">식당 승인</button></div>`:r.status==='APPROVED'?`<p><a class="btn secondary" href="#restaurant/${r.restaurant_id}">공개 식당 보기</a></p>`:`<p>반려 사유: ${esc(r.reason)}</p>`}`;
      const submit=async target=>{const reason=$('#reject-reason').value.trim();if(target==='REJECTED'&&!reason)return notify('반려 사유를 입력하세요.');if(!confirm(target==='APPROVED'?'식당을 승인하고 공개하시겠습니까?':'식당 등록 요청을 반려하시겠습니까?'))return;const buttons=panel.querySelectorAll('button');buttons.forEach(b=>b.disabled=true);try{await post('/admin/registrations/'+r.id+'/status',{status:target,reason:target==='REJECTED'?reason:'',submission_key:r.submission_key});notify(target==='APPROVED'?'식당 승인 완료':'신청을 반려했습니다.');render();}catch(e){notify(e.message);buttons.forEach(b=>b.disabled=false);}};
      if(r.status==='PENDING'){$('#approve-request').onclick=()=>submit('APPROVED');$('#reject-request').onclick=()=>submit('REJECTED');}
    }catch(e){notify(e.message);}});
}
function denied(group){root.innerHTML=page('접근 권한이 없습니다',group+' 그룹의 로그인 계정이 필요합니다.')+`<section class="shell section">${empty('상단에서 로그인하거나 식당 찾기로 돌아가세요.')}</section>`;}
async function render(){const id=++renderId;const [path,params='']=location.hash.slice(1).split('?');try{if(/^restaurant\/\d+$/.test(path))await detail(path.split('/')[1],id);else if(path==='my')await my(id);else if(path==='owner')await owner(id);else if(path==='admin')await admin(id,params);else await home(params,id);}catch(e){if(id===renderId)root.innerHTML=page('서비스 안내','요청을 완료하지 못했습니다.')+`<div class="shell section">${empty(e.message)}<a class="btn secondary" href="#home">식당 찾기</a></div>`;}}
async function start(){try{config=await api('/config');const banner=$('#demo-banner');
  banner.hidden=!(config.demo||config.read_only);
  if(config.read_only)banner.textContent='서비스 복구 중에는 조회만 가능합니다. 최근 변경 사항이 보이지 않을 수 있습니다.';
  if(!config.demo){try{await callback();}catch(e){notify(e.message);}}if(token){try{me=await api('/me');}catch(e){notify(e.message);}}nav();if(me&&!me.groups.some(g=>['MEMBER','OWNER','ADMIN'].includes(g)))notify('그룹 권한이 배정되지 않았습니다. 관리자에게 문의하세요.');window.addEventListener('hashchange',()=>{window.scrollTo(0,0);render();});render();}catch(e){root.innerHTML=`<div class="shell section">${empty('서비스 연결 실패: '+e.message)}</div>`;}}
start();
