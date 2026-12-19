"""Run from was/ with python -m pytest -q tests after dependency install."""
import os, sys, tempfile, io, json
from PIL import Image
from pathlib import Path
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo
import pytest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ['DEMO_MODE']='true'
test_url=os.getenv('TEST_DATABASE_URL','sqlite:///:memory:')
if not test_url.startswith('sqlite:'):
    from sqlalchemy import make_url
    if make_url(test_url).database != 'soldining_test': raise RuntimeError('Use dedicated soldining_test database')
os.environ['DATABASE_URL']=test_url
os.environ['LOCAL_IMAGE_DIR']=tempfile.mkdtemp(prefix='soldining-test-')
from app import app, Base, engine, Session, Restaurant, Menu, image_store, RestaurantRequest

@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setattr(image_store,"root",tmp_path)
    Base.metadata.drop_all(engine); Base.metadata.create_all(engine)
    with Session() as db:
        for i, owner in enumerate(['demo-owner','demo-owner2']):
            r=Restaurant(owner_sub=owner,name=f'Test {i}',region='종로',category='한식',description='test',address='test')
            r.menus=[Menu(name='Menu',price=10000,description='test')];db.add(r)
        db.commit()
    return app.test_client()

def hdr(role): return {'Authorization':f'Bearer demo-{role}'}
def payload(): return {'restaurant_id':1,'menu_id':1,'visit_date':(datetime.now(ZoneInfo('Asia/Seoul'))+timedelta(days=1)).date().isoformat(),'visit_time':'18:00','guests':2}
def create(c):
    res=c.post('/api/reservations',json=payload(),headers=hdr('member'));assert res.status_code==201;return res.json['id']
def test_public_and_auth(client):
    assert len(client.get('/api/restaurants').json)==2
    assert client.post('/api/reservations',json=payload()).status_code==401
    assert client.post('/api/reservations',json=payload(),headers=hdr('owner')).status_code==403
    assert client.get('/api/owner/reservations',headers=hdr('admin')).status_code==403

def test_member_scope_and_status(client):
    rid=create(client)
    assert len(client.get('/api/reservations/me',headers=hdr('member')).json)==1
    assert client.get('/api/reservations/me',headers=hdr('member2')).json==[]
    assert client.post(f'/api/reservations/{rid}/cancel',headers=hdr('member2')).status_code==404
    assert client.post(f'/api/reservations/{rid}/cancel',headers=hdr('member')).json['status']=='CANCELLED'
    assert client.post(f'/api/owner/reservations/{rid}/status',json={'status':'APPROVED'},headers=hdr('owner')).status_code==409

def test_owner_scope(client):
    rid=create(client)
    assert client.get('/api/owner/reservations',headers=hdr('owner2')).json==[]
    assert client.post(f'/api/owner/reservations/{rid}/status',json={'status':'APPROVED'},headers=hdr('owner2')).status_code==404
    assert client.post(f'/api/owner/reservations/{rid}/status',json={'status':'APPROVED'},headers=hdr('owner')).json['status']=='APPROVED'
    assert client.get('/api/reservations/me',headers=hdr('member')).json[0]['status']=='APPROVED'

def test_validation_and_registration(client):
    p=payload();p['menu_id']=2
    assert client.post('/api/reservations',json=p,headers=hdr('member')).status_code==400
    p=payload();p['guests']=99
    assert client.post('/api/reservations',json=p,headers=hdr('member')).status_code==400
    assert client.post('/api/owner/restaurants',headers=hdr('member')).status_code==403
    assert client.post('/api/owner/restaurants',headers=hdr('owner')).status_code==409


def application_payload():
    return {'name':'솔다이닝 테스트 식당','region':'성수','category':'카페','address':'서울 성수','description':'test', 'menus':[{'name':'커피','price':5000,'description':'신선한 원두'},{'name':'케이크','price':8000,'description':'디저트'}]}


def jpeg():
    out=io.BytesIO();Image.new('RGB',(60,40),'orange').save(out,'JPEG');out.seek(0);return out


def register_request(c, invalid=False):
    data={'payload':json.dumps(application_payload()),'image_0':(jpeg(),'coffee.jpg'),'image_1':(io.BytesIO(b'not an image') if invalid else jpeg(),'cake.jpg')}
    return c.post('/api/owner/restaurants',data=data,headers=hdr('new-owner'),content_type='multipart/form-data')


def review(c,req,status='APPROVED',reason='',role='admin'):
    return c.post(f'/api/admin/registrations/{req["id"]}/status',json={'status':status,'reason':reason,'submission_key':req['submission_key']},headers=hdr(role))


def test_approval_workflow(client):
    assert client.get('/api/owner/registration',headers=hdr('new-owner')).json is None
    r=register_request(client);assert r.status_code==201;req=r.json
    assert req['status']=='PENDING'
    assert len(client.get('/api/restaurants').json)==2
    assert client.get('/api/owner/restaurants',headers=hdr('new-owner')).json==[]
    assert not list(image_store.root.rglob('*.jpg'))
    assert register_request(client).status_code==409
    assert client.get('/api/admin/registrations',headers=hdr('owner')).status_code==403
    assert client.get(f'/api/admin/registrations/{req["id"]}',headers=hdr('member')).status_code==403
    details=client.get(f'/api/admin/registrations/{req["id"]}',headers=hdr('admin')).json
    assert details['menus'][0]['preview'].startswith('data:image/jpeg;base64,')
    assert review(client,req,role='new-owner').status_code==403
    done=review(client,req);assert done.status_code==200;assert done.json['status']=='APPROVED'
    assert len(list(image_store.root.rglob('*.jpg')))==2
    assert review(client,req).status_code==409
    rows=client.get('/api/restaurants').json;assert len(rows)==3
    new=next(x for x in rows if x['name']==application_payload()['name'])
    img=client.get(new['menus'][0]['image_url']);assert img.status_code==200 and img.mimetype=='image/jpeg'
    assert img.data[:2]==b'\xff\xd8'
    assert len(client.get('/api/owner/restaurants',headers=hdr('new-owner')).json)==1
    assert not client.get('/api/admin/registrations',headers=hdr('admin')).json
    d=payload();d.update(restaurant_id=new['id'],menu_id=new['menus'][0]['id'])
    res=client.post('/api/reservations',json=d,headers=hdr('member'));assert res.status_code==201
    assert client.post(f'/api/owner/reservations/{res.json["id"]}/status',json={'status':'APPROVED'},headers=hdr('new-owner')).status_code==200


def test_reject_and_resubmit(client):
    assert register_request(client,invalid=True).status_code==400
    req=register_request(client).json
    assert review(client,req,'REJECTED').status_code==400
    assert review(client,req,'REJECTED','사진 확인 필요').status_code==200
    assert not list(image_store.root.rglob('*.jpg'))
    new=register_request(client);assert new.status_code==201
    assert new.json['submission_key']!=req['submission_key']
    assert review(client,req).status_code==409
    assert review(client,new.json).status_code==200


def test_upload_failure_preserves_pending(client, monkeypatch):
    req=register_request(client).json
    original=image_store.put
    def broken(*args): raise OSError('test')
    monkeypatch.setattr(image_store,'put',broken)
    assert review(client,req).status_code==503
    assert client.get('/api/owner/registration',headers=hdr('new-owner')).json['status']=='PENDING'
    assert len(client.get('/api/restaurants').json)==2
    monkeypatch.setattr(image_store,'put',original)
    assert review(client,req).status_code==200


def test_azure_dr_reservations_use_normal_member_permissions(client, monkeypatch):
    import app as service
    monkeypatch.setattr(service, "DR_SOURCE", "db.example.test")
    assert client.post("/api/reservations", json=payload()).status_code == 401
    assert client.post("/api/reservations", json=payload(), headers=hdr("owner")).status_code == 403
    rid = create(client)
    assert client.post(f"/api/reservations/{rid}/cancel", headers=hdr("member")).status_code == 200


def test_dr_health_checks_mysql_and_replication_without_grant_filter(client, monkeypatch):
    import app as service
    from unittest.mock import MagicMock

    db = MagicMock()
    monkeypatch.setattr(service, "DR_SOURCE", "db.example.test")
    monkeypatch.setattr(service, "routed_session", lambda: db)
    assert client.get("/api/dr-ready").status_code == 503
    db.execute.return_value.one.return_value = (0, 0)
    assert client.get("/api/dr-ready").status_code == 503
    db.execute.return_value.mappings.return_value.all.return_value = [dict(
        Source_User="soldining_dr_repl", Source_Host=service.DR_SOURCE, Source_Port=3306,
        Source_UUID="uuid", Source_SSL_Allowed="Yes", Replica_SQL_Running="Yes",
        Replica_IO_Running="Yes", Last_SQL_Errno=0, Last_IO_Errno=0, Seconds_Behind_Source=0)]
    assert client.get("/api/dr-ready").status_code == 200
    db.execute.return_value.one.return_value = (1, 0)
    assert client.get("/api/dr-ready").status_code == 503
    assert not any("GRANTS" in str(call.args[0]) for call in db.execute.call_args_list)
