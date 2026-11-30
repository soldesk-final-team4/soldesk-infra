import os
from datetime import datetime, date, time
from zoneinfo import ZoneInfo
from functools import wraps
from flask import Flask, jsonify, request, g
from sqlalchemy import (create_engine, String, Integer, ForeignKey, DateTime, Date, Time, CheckConstraint, select, func, update, text)
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, relationship, sessionmaker
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
import jwt

app = Flask(__name__)
app.config['MAX_CONTENT_LENGTH'] = 64 * 1024
DEMO = os.getenv('DEMO_MODE', 'false').lower() == 'true'
REGION = os.getenv('COGNITO_REGION', 'ap-northeast-2')
POOL = os.getenv('COGNITO_USER_POOL_ID', '')
CLIENT = os.getenv('COGNITO_CLIENT_ID', '')
DOMAIN = os.getenv('COGNITO_DOMAIN', '').rstrip('/')
ISSUER = f'https://cognito-idp.{REGION}.amazonaws.com/{POOL}'
if not DEMO and not all((POOL, CLIENT, DOMAIN)):
    raise RuntimeError('Cognito configuration required (or explicit local DEMO_MODE=true)')
if not DEMO and not DOMAIN.startswith('https://'):
    raise RuntimeError('COGNITO_DOMAIN must be https://')
jwks = jwt.PyJWKClient(f'{ISSUER}/.well-known/jwks.json', timeout=5) if not DEMO else None
engine = create_engine(os.environ['DATABASE_URL'], pool_pre_ping=True)
Session = sessionmaker(bind=engine, expire_on_commit=False)
KST = ZoneInfo('Asia/Seoul')
class Base(DeclarativeBase): pass
class Restaurant(Base):
    __tablename__ = 'restaurants'
    id: Mapped[int] = mapped_column(primary_key=True)
    owner_sub: Mapped[str] = mapped_column(String(128), index=True)
    name: Mapped[str] = mapped_column(String(100))
    region: Mapped[str] = mapped_column(String(60), index=True)
    category: Mapped[str] = mapped_column(String(40))
    description: Mapped[str] = mapped_column(String(500))
    address: Mapped[str] = mapped_column(String(200))
    menus: Mapped[list['Menu']] = relationship(back_populates='restaurant', cascade='all, delete-orphan', order_by='Menu.id')
class Menu(Base):
    __tablename__ = 'menus'
    id: Mapped[int] = mapped_column(primary_key=True)
    restaurant_id: Mapped[int] = mapped_column(ForeignKey('restaurants.id'), index=True)
    name: Mapped[str] = mapped_column(String(100))
    price: Mapped[int] = mapped_column(Integer)
    description: Mapped[str] = mapped_column(String(300))
    restaurant: Mapped[Restaurant] = relationship(back_populates='menus')
    __table_args__ = (CheckConstraint('price >= 0'),)
class Reservation(Base):
    __tablename__ = 'reservations'
    id: Mapped[int] = mapped_column(primary_key=True)
    member_sub: Mapped[str] = mapped_column(String(128), index=True)
    restaurant_id: Mapped[int] = mapped_column(ForeignKey('restaurants.id'), index=True)
    menu_id: Mapped[int] = mapped_column(ForeignKey('menus.id'))
    visit_date: Mapped[date] = mapped_column(Date)
    visit_time: Mapped[time] = mapped_column(Time)
    guests: Mapped[int] = mapped_column(Integer)
    unit_price: Mapped[int] = mapped_column(Integer)
    status: Mapped[str] = mapped_column(String(12), default='PENDING')
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(KST))
    restaurant: Mapped[Restaurant] = relationship()
    menu: Mapped[Menu] = relationship()
    __table_args__ = (CheckConstraint('guests BETWEEN 1 AND 12'), CheckConstraint("status IN ('PENDING','APPROVED','CANCELLED')"))

@app.before_request
def open_db(): g.db = Session()
@app.teardown_request
def close_db(_):
    if 'db' in g: g.db.close()
@app.errorhandler(SQLAlchemyError)
def db_error(exc):
    g.db.rollback()
    app.logger.error('Database operation failed: %s', type(exc).__name__)
    return jsonify(error='데이터베이스 처리 중 오류가 발생했습니다.'), 503
@app.errorhandler(413)
def too_large(_): return jsonify(error='요청 크기가 너무 큽니다.'), 413

def fail(message, status=400): return jsonify(error=message), status

def authenticate(*allowed):
    def decorate(fn):
        @wraps(fn)
        def wrapped(*args, **kwargs):
            auth = request.headers.get('Authorization', '')
            if not auth.startswith('Bearer '): return fail('로그인이 필요합니다.', 401)
            token = auth[7:]
            if DEMO:
                profiles = {'demo-member': ('demo-member', ['MEMBER']), 'demo-owner': ('demo-owner', ['OWNER']), 'demo-admin': ('demo-admin', ['ADMIN']), 'demo-member2': ('demo-member2', ['MEMBER']), 'demo-owner2': ('demo-owner2', ['OWNER'])}
                if token not in profiles: return fail('인증 실패', 401)
                g.sub, g.groups = profiles[token]
            else:
                try:
                    key = jwks.get_signing_key_from_jwt(token).key
                    claims = jwt.decode(token, key, algorithms=['RS256'], issuer=ISSUER, options={'verify_aud': False, 'require':['exp','iss','sub','token_use','client_id']})
                    if claims['token_use'] != 'access' or claims['client_id'] != CLIENT: return fail('잘못된 토큰입니다.', 401)
                    g.sub = claims['sub']; g.groups = claims.get('cognito:groups', [])
                    if not isinstance(g.groups, list): return fail('잘못된 그룹 정보', 401)
                except (jwt.PyJWTError, ValueError): return fail('로그인이 만료되었거나 유효하지 않습니다.', 401)
            if allowed and not set(allowed).intersection(g.groups): return fail('이 기능에 대한 권한이 없습니다.', 403)
            return fn(*args, **kwargs)
        return wrapped
    return decorate

def string(data, key, maxlen, required=True):
    value = data.get(key, '')
    if not isinstance(value, str) or len(value.strip()) > maxlen or (required and not value.strip()): raise ValueError(f'{key} 값을 확인하세요.')
    return value.strip()
def integer(data, key, minval, maxval):
    value = data.get(key)
    if type(value) is not int or not minval <= value <= maxval: raise ValueError(f'{key} 값을 확인하세요.')
    return value

def body():
    data = request.get_json(silent=True)
    if not isinstance(data, dict): raise ValueError('JSON 요청이 필요합니다.')
    return data

def menu_json(m): return dict(id=m.id, name=m.name, price=m.price, description=m.description)
def restaurant_json(r):
    return dict(id=r.id, name=r.name, region=r.region, category=r.category, description=r.description, address=r.address, menus=[menu_json(m) for m in r.menus], min_price=min((m.price for m in r.menus), default=0))
def reservation_json(r):
    return dict(id=r.id, restaurant_id=r.restaurant_id, restaurant=r.restaurant.name, menu=r.menu.name, visit_date=r.visit_date.isoformat(), visit_time=r.visit_time.strftime('%H:%M'), guests=r.guests, unit_price=r.unit_price, total=r.guests*r.unit_price, status=r.status)

@app.get('/api/config')
def config(): return jsonify(demo=DEMO, cognito_domain=DOMAIN if not DEMO else '', client_id=CLIENT if not DEMO else '')
@app.get('/api/health')
def health(): return jsonify(status='ok')
@app.get('/api/ready')
def ready():
    g.db.execute(text('SELECT 1')); return jsonify(status='ready')
@app.get('/api/me')
@authenticate()
def me(): return jsonify(sub=g.sub, groups=g.groups)
@app.get('/api/restaurants')
def restaurants():
    stmt = select(Restaurant).order_by(Restaurant.id)
    for field in ('region','category'):
        val = request.args.get(field, '').strip()[:100]
        if val: stmt=stmt.where(getattr(Restaurant,field)==val)
    q=request.args.get('q','').strip()[:100]
    if q:
        from sqlalchemy import or_
        stmt=stmt.where(or_(Restaurant.name.contains(q, autoescape=True), Restaurant.description.contains(q,autoescape=True),Restaurant.region.contains(q,autoescape=True),Restaurant.category.contains(q,autoescape=True)))
    return jsonify([restaurant_json(r) for r in g.db.scalars(stmt.limit(100))])
@app.get('/api/restaurants/<int:rid>')
def restaurant(rid):
    r=g.db.get(Restaurant,rid)
    return jsonify(restaurant_json(r)) if r else fail('식당을 찾을 수 없습니다.',404)
@app.post('/api/reservations')
@authenticate('MEMBER')
def reserve():
    try:
        d=body(); rid=integer(d,'restaurant_id',1,2**31-1); mid=integer(d,'menu_id',1,2**31-1); guests=integer(d,'guests',1,12)
        vd=date.fromisoformat(string(d,'visit_date',10)); vt=time.fromisoformat(string(d,'visit_time',5))
        if datetime.combine(vd,vt,tzinfo=KST)<=datetime.now(KST): raise ValueError('미래의 예약 시간을 선택하세요.')
        if (vd-datetime.now(KST).date()).days>90: raise ValueError('90일 이내 날짜를 선택하세요.')
        if not time(11)<=vt<=time(21,30) or vt.minute not in (0,30): raise ValueError('11:00~21:30 사이 30분 단위로 선택하세요.')
        m=g.db.get(Menu,mid)
        if not m or m.restaurant_id!=rid: raise ValueError('해당 식당의 메뉴를 선택하세요.')
        r=Reservation(member_sub=g.sub,restaurant_id=rid,menu_id=mid,guests=guests,visit_date=vd,visit_time=vt,unit_price=m.price,status='PENDING')
        g.db.add(r); g.db.commit(); return jsonify(reservation_json(r)),201
    except ValueError as e: return fail(str(e))
@app.get('/api/reservations/me')
@authenticate('MEMBER')
def my_reservations():
    return jsonify([reservation_json(r) for r in g.db.scalars(select(Reservation).where(Reservation.member_sub==g.sub).order_by(Reservation.id.desc()).limit(200))])

def change_status(rid, target, owner=False):
    # Atomic conditional update prevents concurrent approve/cancel from overwriting terminal state.
    scope=Reservation.restaurant_id.in_(select(Restaurant.id).where(Restaurant.owner_sub==g.sub)) if owner else Reservation.member_sub==g.sub
    r=g.db.scalar(select(Reservation).where(Reservation.id==rid,scope))
    if not r: return fail('예약을 찾을 수 없습니다.',404)
    allowed=['PENDING'] if target=='APPROVED' else ['PENDING','APPROVED']
    result=g.db.execute(update(Reservation).where(Reservation.id==rid,scope,Reservation.status.in_(allowed)).values(status=target))
    if result.rowcount!=1: g.db.rollback(); return fail('현재 상태에서는 변경할 수 없습니다.',409)
    g.db.commit(); g.db.refresh(r); return jsonify(reservation_json(r))
@app.post('/api/reservations/<int:rid>/cancel')
@authenticate('MEMBER')
def cancel(rid): return change_status(rid,'CANCELLED')
@app.get('/api/owner/reservations')
@authenticate('OWNER')
def owner_reservations():
    stmt=select(Reservation).join(Restaurant).where(Restaurant.owner_sub==g.sub).order_by(Reservation.id.desc()).limit(200)
    return jsonify([reservation_json(r) for r in g.db.scalars(stmt)])
@app.post('/api/owner/reservations/<int:rid>/status')
@authenticate('OWNER')
def owner_status(rid):
    try: target=body().get('status')
    except ValueError as e: return fail(str(e))
    if target not in ('APPROVED','CANCELLED'): return fail('허용되지 않는 상태입니다.')
    return change_status(rid,target,True)
@app.get('/api/owner/restaurants')
@authenticate('OWNER')
def owner_restaurants(): return jsonify([restaurant_json(r) for r in g.db.scalars(select(Restaurant).where(Restaurant.owner_sub==g.sub).order_by(Restaurant.id))])
@app.post('/api/owner/restaurants')
@authenticate('OWNER')
def register():
    try:
        d=body(); category=string(d,'category',40)
        if category not in ['한식','일식','양식','중식','카페']: raise ValueError('음식 종류를 선택하세요.')
        r=Restaurant(owner_sub=g.sub,name=string(d,'name',100),region=string(d,'region',60),category=category,address=string(d,'address',200),description=string(d,'description',500))
        menus=d.get('menus')
        if not isinstance(menus,list) or not 1<=len(menus)<=20: raise ValueError('메뉴를 1~20개 입력하세요.')
        for m in menus:
            if not isinstance(m,dict): raise ValueError('메뉴 형식을 확인하세요.')
            r.menus.append(Menu(name=string(m,'name',100),price=integer(m,'price',0,10000000),description=string(m,'description',300,False)))
        g.db.add(r); g.db.commit(); return jsonify(restaurant_json(r)),201
    except ValueError as e: return fail(str(e))

@app.cli.command('init-db')
def init_db():
    Base.metadata.create_all(engine)
    print('Schema initialized')
@app.cli.command('seed-demo')
def seed_demo():
    if not DEMO: raise RuntimeError('Demo seed requires DEMO_MODE=true')
    with Session() as db:
        if db.scalar(select(func.count(Restaurant.id))): print('Already seeded'); return
        rows=[('온기 한상','종로','한식','정갈한 제철 식재료로 차린 따뜻한 한식 코스','제철 한상',29000),('스시 하루','강남','일식','셰프의 손길을 담은 신선한 스시와 사시미','스시 오마카세',65000),('오후의 테이블','성수','양식','여유로운 분위기에서 즐기는 파스타와 스테이크','시그니처 파스타',24000),('화연 다이닝','홍대','중식','향긋한 향신료와 깊은 풍미의 중식','셰프 추천 코스',32000),('카페 모먼트','성수','카페','향긋한 커피와 매일 구운 디저트','브런치 세트',18000),('담소 그릴','강남','한식','편안한 공간에서 즐기는 고기 요리','그릴 한상',39000)]
        for name,region,category,desc,menu,price in rows:
            r=Restaurant(owner_sub='demo-owner',name=name,region=region,category=category,description=desc,address=f'서울 {region} (가상 식당)')
            r.menus=[Menu(name=menu,price=price,description='대표 메뉴 · 1인 가격'),Menu(name='프리미엄 코스',price=price+15000,description='추천 메뉴와 디저트 구성')];db.add(r)
        db.commit(); print('Demo restaurants seeded')
