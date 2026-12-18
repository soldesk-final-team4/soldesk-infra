import os
import json
import base64
import uuid
import time as clock
from threading import RLock
from flask import Response
from storage import ImageStore, normalize_image
from db_config import database_settings
from datetime import datetime, date, time
from zoneinfo import ZoneInfo
from functools import wraps
from flask import Flask, jsonify, request, g
from sqlalchemy import (create_engine, String, Integer, ForeignKey,
                        DateTime, Date, Time, CheckConstraint, JSON, select, func, update, text)
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, relationship, sessionmaker
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
import jwt
import dr_readonly

app = Flask(__name__)
app.config['MAX_CONTENT_LENGTH'] = 24 * 1024 * 1024
DEMO = os.getenv('DEMO_MODE', 'false').lower() == 'true'
CDN_IMAGE_ENABLED = os.getenv('CDN_IMAGE_ENABLED', 'false').lower() == 'true'
REGION = os.getenv('COGNITO_REGION', 'ap-northeast-2')
POOL = os.getenv('COGNITO_USER_POOL_ID', '')
CLIENT = os.getenv('COGNITO_CLIENT_ID', '')
DOMAIN = os.getenv('COGNITO_DOMAIN', '').rstrip('/')
ISSUER = f'https://cognito-idp.{REGION}.amazonaws.com/{POOL}'
if not DEMO and not all((POOL, CLIENT, DOMAIN)):
    raise RuntimeError(
        'Cognito configuration required (or explicit local DEMO_MODE=true)')
if not DEMO and not DOMAIN.startswith('https://'):
    raise RuntimeError('COGNITO_DOMAIN must be https://')
jwks = jwt.PyJWKClient(f'{ISSUER}/.well-known/jwks.json',
                       timeout=5) if not DEMO else None
FAILOVER_PARAMETER = os.getenv(
    'DB_FAILOVER_STATE_PARAMETER') if not DEMO else None
DR_READ_ONLY = os.getenv("DR_READ_ONLY", "false").lower() == "true"
DR_SOURCE = os.getenv("DR_SOURCE_HOST")
if DR_READ_ONLY and (DEMO or FAILOVER_PARAMETER or not DR_SOURCE):
    raise RuntimeError("Azure DR requires a dedicated read-only connection")
engine = None
Session = None
active_secret_arn = None
state_expires = 0.0
route_state = None
route_lock = RLock()

if not FAILOVER_PARAMETER:
    db_url, db_args = database_settings(DEMO)
    if DR_READ_ONLY and (db_url.username != 'sol_dr_reader' or
                         not (db_url.host or '').endswith('.mysql.database.azure.com')):
        raise RuntimeError('Invalid Azure reader')
    engine = create_engine(db_url, connect_args=db_args,
                           pool_pre_ping=True, pool_recycle=300)
    Session = sessionmaker(bind=engine, expire_on_commit=False)

image_store = ImageStore(DEMO)


def routed_session():
    global engine, Session, active_secret_arn, state_expires, route_state
    if not FAILOVER_PARAMETER:
        return Session()

    with route_lock:
        now = clock.monotonic()
        if now >= state_expires:
            import boto3
            from botocore.config import Config
            client = boto3.client(
                'ssm', region_name=os.getenv('AWS_REGION', 'ap-northeast-2'),
                config=Config(connect_timeout=2, read_timeout=3,
                              retries={'total_max_attempts': 2})
            )
            route_state = json.loads(client.get_parameter(
                Name=FAILOVER_PARAMETER)['Parameter']['Value'])
            state_expires = clock.monotonic() + 5

        # Enforce the routing state on every request, including cache hits.
        if route_state.get('state') not in (
            'NORMAL',
            'EC2_PRIMARY',
            'RECOVERING_RDS'
        ):
            raise RuntimeError('Database failover or failback in progress')

        arn = route_state['secret_arn']
        if arn != active_secret_arn or Session is None:
            url, args = database_settings(DEMO, secret_arn=arn)
            candidate = create_engine(
                url, connect_args=args, pool_pre_ping=True, pool_recycle=300)
            try:
                with candidate.connect() as conn:
                    if tuple(conn.execute(text('SELECT @@read_only, @@super_read_only')).one()) != (0, 0):
                        raise RuntimeError('Selected database is not writable')
            except Exception:
                candidate.dispose()
                raise
            old = engine
            engine = candidate
            Session = sessionmaker(bind=engine, expire_on_commit=False)
            active_secret_arn = arn
            if old is not None:
                old.dispose()
            app.logger.info('Active DB route changed: %s',
                            route_state['state'])
        return Session()


KST = ZoneInfo('Asia/Seoul')


class Base(DeclarativeBase):
    pass


class Restaurant(Base):
    __tablename__ = 'restaurants'
    id: Mapped[int] = mapped_column(primary_key=True)
    owner_sub: Mapped[str] = mapped_column(String(128), index=True)
    name: Mapped[str] = mapped_column(String(100))
    region: Mapped[str] = mapped_column(String(60), index=True)
    category: Mapped[str] = mapped_column(String(40))
    description: Mapped[str] = mapped_column(String(500))
    address: Mapped[str] = mapped_column(String(200))
    menus: Mapped[list['Menu']] = relationship(
        back_populates='restaurant', cascade='all, delete-orphan', order_by='Menu.id')


class Menu(Base):
    __tablename__ = 'menus'
    id: Mapped[int] = mapped_column(primary_key=True)
    restaurant_id: Mapped[int] = mapped_column(
        ForeignKey('restaurants.id'), index=True)
    name: Mapped[str] = mapped_column(String(100))
    price: Mapped[int] = mapped_column(Integer)
    description: Mapped[str] = mapped_column(String(300))
    image_key: Mapped[str | None] = mapped_column(String(255), nullable=True)
    restaurant: Mapped[Restaurant] = relationship(back_populates='menus')
    __table_args__ = (CheckConstraint('price >= 0'),)


class Reservation(Base):
    __tablename__ = 'reservations'
    id: Mapped[int] = mapped_column(primary_key=True)
    member_sub: Mapped[str] = mapped_column(String(128), index=True)
    restaurant_id: Mapped[int] = mapped_column(
        ForeignKey('restaurants.id'), index=True)
    menu_id: Mapped[int] = mapped_column(ForeignKey('menus.id'))
    visit_date: Mapped[date] = mapped_column(Date)
    visit_time: Mapped[time] = mapped_column(Time)
    guests: Mapped[int] = mapped_column(Integer)
    unit_price: Mapped[int] = mapped_column(Integer)
    status: Mapped[str] = mapped_column(String(12), default='PENDING')
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=lambda: datetime.now(KST))
    restaurant: Mapped[Restaurant] = relationship()
    menu: Mapped[Menu] = relationship()
    __table_args__ = (CheckConstraint('guests BETWEEN 1 AND 12'), CheckConstraint(
        "status IN ('PENDING','APPROVED','CANCELLED')"))


class RestaurantRequest(Base):
    __tablename__ = 'restaurant_requests'
    id: Mapped[int] = mapped_column(primary_key=True)
    owner_sub: Mapped[str] = mapped_column(String(128), unique=True)
    submission_key: Mapped[str] = mapped_column(String(32), unique=True)
    status: Mapped[str] = mapped_column(
        String(12), default='PENDING', index=True)
    payload: Mapped[dict] = mapped_column(JSON)
    reason: Mapped[str] = mapped_column(String(500), default='')
    restaurant_id: Mapped[int | None] = mapped_column(
        ForeignKey('restaurants.id'), nullable=True)
    created_at: Mapped[datetime] = mapped_column(
        DateTime, default=lambda: datetime.now(KST).replace(tzinfo=None))
    reviewed_at: Mapped[datetime | None] = mapped_column(
        DateTime, nullable=True)
    reviewed_by: Mapped[str | None] = mapped_column(String(128), nullable=True)
    __table_args__ = (CheckConstraint(
        "status IN ('PENDING','APPROVED','REJECTED')"),)


@app.before_request
def open_db():
    if DR_READ_ONLY and request.method not in ('GET', 'HEAD', 'OPTIONS'):
        return jsonify(error='장애 복구 중에는 조회만 가능합니다.'), 403
    if request.path == '/api/health':
        return
    try:
        g.db = routed_session()
    except Exception as exc:
        app.logger.warning(
            'Database routing unavailable: %s', type(exc).__name__)
        return jsonify(error='데이터베이스 연결 전환 중입니다.'), 503


@app.teardown_request
def close_db(_):
    if 'db' in g:
        g.db.close()


@app.errorhandler(SQLAlchemyError)
def db_error(exc):
    if 'db' in g:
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
            if not auth.startswith('Bearer '):
                return fail('로그인이 필요합니다.', 401)
            token = auth[7:]
            if DEMO:
                profiles = {'demo-member': ('demo-member', ['MEMBER']), 'demo-owner': ('demo-owner', ['OWNER']), 'demo-admin': ('demo-admin', ['ADMIN']), 'demo-member2': (
                    'demo-member2', ['MEMBER']), 'demo-owner2': ('demo-owner2', ['OWNER']), 'demo-new-owner': ('demo-new-owner', ['OWNER'])}
                if token not in profiles:
                    return fail('인증 실패', 401)
                g.sub, g.groups = profiles[token]
            else:
                try:
                    key = jwks.get_signing_key_from_jwt(token).key
                    claims = jwt.decode(token, key, algorithms=['RS256'], issuer=ISSUER, options={
                                        'verify_aud': False, 'require': ['exp', 'iss', 'sub', 'token_use', 'client_id']})
                    if claims['token_use'] != 'access' or claims['client_id'] != CLIENT:
                        return fail('잘못된 토큰입니다.', 401)
                    g.sub = claims['sub']
                    g.groups = claims.get('cognito:groups', [])
                    if not isinstance(g.groups, list):
                        return fail('잘못된 그룹 정보', 401)
                except (jwt.PyJWTError, ValueError):
                    return fail('로그인이 만료되었거나 유효하지 않습니다.', 401)
            if allowed and not set(allowed).intersection(g.groups):
                return fail('이 기능에 대한 권한이 없습니다.', 403)
            return fn(*args, **kwargs)
        return wrapped
    return decorate


def string(data, key, maxlen, required=True):
    value = data.get(key, '')
    if not isinstance(value, str) or len(value.strip()) > maxlen or (required and not value.strip()):
        raise ValueError(f'{key} 값을 확인하세요.')
    return value.strip()


def integer(data, key, minval, maxval):
    value = data.get(key)
    if type(value) is not int or not minval <= value <= maxval:
        raise ValueError(f'{key} 값을 확인하세요.')
    return value


def body():
    data = request.get_json(silent=True)
    if not isinstance(data, dict):
        raise ValueError('JSON 요청이 필요합니다.')
    return data


def menu_image_url(m):
    if not m.image_key:
        return None

    if CDN_IMAGE_ENABLED and not DEMO and m.image_key.startswith('approved/'):
        return f'/{m.image_key}'

    return f'/api/images/menu/{m.id}'


def menu_json(m):
    return dict(
        id=m.id,
        name=m.name,
        price=m.price,
        description=m.description,
        image_url=menu_image_url(m)
    )


def restaurant_json(r):
    return dict(
        id=r.id,
        name=r.name,
        region=r.region,
        category=r.category,
        description=r.description,
        address=r.address,
        menus=[menu_json(m) for m in r.menus],
        image_url=next(
            (menu_image_url(m) for m in r.menus if m.image_key),
            None
        ),
        min_price=min(
            (m.price for m in r.menus),
            default=0
        )
    )


def reservation_json(r):
    return dict(id=r.id, restaurant_id=r.restaurant_id, restaurant=r.restaurant.name, menu=r.menu.name, visit_date=r.visit_date.isoformat(), visit_time=r.visit_time.strftime('%H:%M'), guests=r.guests, unit_price=r.unit_price, total=r.guests*r.unit_price, status=r.status)


@app.get('/api/config')
def config(): return jsonify(demo=DEMO, read_only=DR_READ_ONLY, cognito_domain=DOMAIN if not DEMO else '',
                             client_id=CLIENT if not DEMO else '')


@app.get('/api/health')
def health(): return jsonify(status='ok')


@app.get('/api/ready')
def ready():
    if DR_READ_ONLY:
        return jsonify(status='read-only'), 503
    if DEMO:
        g.db.execute(text('SELECT 1'))
    elif tuple(g.db.execute(text('SELECT @@read_only, @@super_read_only')).one()) != (0, 0):
        return jsonify(status='not-ready'), 503
    return jsonify(status='ready')


@app.get('/api/dr-ready')
def dr_ready():
    if not DR_READ_ONLY or not dr_readonly.ready(g.db, DR_SOURCE):
        return jsonify(status='unavailable'), 503
    return jsonify(status='read-only')


@app.get('/api/me')
@authenticate()
def me(): return jsonify(sub=g.sub, groups=g.groups)


@app.get('/api/restaurants')
def restaurants():
    stmt = select(Restaurant).order_by(Restaurant.id)
    for field in ('region', 'category'):
        val = request.args.get(field, '').strip()[:100]
        if val:
            stmt = stmt.where(getattr(Restaurant, field) == val)
    q = request.args.get('q', '').strip()[:100]
    if q:
        from sqlalchemy import or_
        stmt = stmt.where(or_(Restaurant.name.contains(q, autoescape=True), Restaurant.description.contains(
            q, autoescape=True), Restaurant.region.contains(q, autoescape=True), Restaurant.category.contains(q, autoescape=True)))
    return jsonify([restaurant_json(r) for r in g.db.scalars(stmt.limit(100))])


@app.get('/api/restaurants/<int:rid>')
def restaurant(rid):
    r = g.db.get(Restaurant, rid)
    return jsonify(restaurant_json(r)) if r else fail('식당을 찾을 수 없습니다.', 404)


@app.post('/api/reservations')
@authenticate('MEMBER')
def reserve():
    try:
        d = body()
        rid = integer(d, 'restaurant_id', 1, 2**31-1)
        mid = integer(d, 'menu_id', 1, 2**31-1)
        guests = integer(d, 'guests', 1, 12)
        vd = date.fromisoformat(string(d, 'visit_date', 10))
        vt = time.fromisoformat(string(d, 'visit_time', 5))
        if datetime.combine(vd, vt, tzinfo=KST) <= datetime.now(KST):
            raise ValueError('미래의 예약 시간을 선택하세요.')
        if (vd-datetime.now(KST).date()).days > 90:
            raise ValueError('90일 이내 날짜를 선택하세요.')
        if not time(11) <= vt <= time(21, 30) or vt.minute not in (0, 30):
            raise ValueError('11:00~21:30 사이 30분 단위로 선택하세요.')
        m = g.db.get(Menu, mid)
        if not m or m.restaurant_id != rid:
            raise ValueError('해당 식당의 메뉴를 선택하세요.')
        r = Reservation(member_sub=g.sub, restaurant_id=rid, menu_id=mid, guests=guests,
                        visit_date=vd, visit_time=vt, unit_price=m.price, status='PENDING')
        g.db.add(r)
        g.db.commit()
        return jsonify(reservation_json(r)), 201
    except ValueError as e:
        return fail(str(e))


@app.get('/api/reservations/me')
@authenticate('MEMBER')
def my_reservations():
    return jsonify([reservation_json(r) for r in g.db.scalars(select(Reservation).where(Reservation.member_sub == g.sub).order_by(Reservation.id.desc()).limit(200))])


def change_status(rid, target, owner=False):
    # Atomic conditional update prevents concurrent approve/cancel from overwriting terminal state.
    scope = Reservation.restaurant_id.in_(select(Restaurant.id).where(
        Restaurant.owner_sub == g.sub)) if owner else Reservation.member_sub == g.sub
    r = g.db.scalar(select(Reservation).where(Reservation.id == rid, scope))
    if not r:
        return fail('예약을 찾을 수 없습니다.', 404)
    allowed = ['PENDING'] if target == 'APPROVED' else ['PENDING', 'APPROVED']
    result = g.db.execute(update(Reservation).where(
        Reservation.id == rid, scope, Reservation.status.in_(allowed)).values(status=target))
    if result.rowcount != 1:
        g.db.rollback()
        return fail('현재 상태에서는 변경할 수 없습니다.', 409)
    g.db.commit()
    g.db.refresh(r)
    reservation = reservation_json(r)

    if owner and target == 'APPROVED' and not DEMO and os.getenv('RESERVATION_EVENT_BUS'):
        event_id = str(uuid.uuid4())
        try:
            from notifications import publish_reservation_approved

            detail = dict(reservation)
            detail['reservation_id'] = detail.pop('id')
            detail.update(
                event_id=event_id,
                member_sub=r.member_sub,
                previous_status='PENDING',
                status='APPROVED',
                unit_price=str(r.unit_price),
                total=str(r.guests * r.unit_price),
            )
            publish_reservation_approved(detail)
        except Exception:
            app.logger.exception(
                'Reservation approval event failed: reservation_id=%s event_id=%s',
                rid, event_id,
            )

    return jsonify(reservation)


@app.post('/api/reservations/<int:rid>/cancel')
@authenticate('MEMBER')
def cancel(rid): return change_status(rid, 'CANCELLED')


@app.get('/api/owner/reservations')
@authenticate('OWNER')
def owner_reservations():
    stmt = select(Reservation).join(Restaurant).where(
        Restaurant.owner_sub == g.sub).order_by(Reservation.id.desc()).limit(200)
    return jsonify([reservation_json(r) for r in g.db.scalars(stmt)])


@app.post('/api/owner/reservations/<int:rid>/status')
@authenticate('OWNER')
def owner_status(rid):
    try:
        target = body().get('status')
    except ValueError as e:
        return fail(str(e))
    if target not in ('APPROVED', 'CANCELLED'):
        return fail('허용되지 않는 상태입니다.')
    return change_status(rid, target, True)


@app.get('/api/owner/restaurants')
@authenticate('OWNER')
def owner_restaurants(): return jsonify([restaurant_json(r) for r in g.db.scalars(
    select(Restaurant).where(Restaurant.owner_sub == g.sub).order_by(Restaurant.id))])


def request_json(r, preview=False):
    payload = r.payload
    menus = []
    for i, m in enumerate(payload['menus']):
        row = {k: m[k] for k in ('name', 'price', 'description')}
        if preview and m.get('image'):
            row['preview'] = 'data:image/jpeg;base64,' + m['image']
        menus.append(row)
    return dict(id=r.id, status=r.status, reason=r.reason, restaurant_id=r.restaurant_id,
                submission_key=r.submission_key, created_at=r.created_at.isoformat(), reviewed_at=r.reviewed_at.isoformat() if r.reviewed_at else None,
                **{k: payload[k] for k in ('name', 'region', 'category', 'description', 'address')}, menus=menus)


@app.get('/api/owner/registration')
@authenticate('OWNER')
def owner_registration():
    r = g.db.scalar(select(RestaurantRequest).where(
        RestaurantRequest.owner_sub == g.sub))
    return jsonify(request_json(r) if r else None)


@app.post('/api/owner/restaurants')
@authenticate('OWNER')
def register():
    # Requests are staged in MySQL, not exposed as live restaurants and not uploaded to S3 yet.
    if g.db.scalar(select(Restaurant.id).where(Restaurant.owner_sub == g.sub).limit(1)):
        return fail('이미 등록된 식당이 있습니다.', 409)
    try:
        existing = g.db.scalar(select(RestaurantRequest).where(
            RestaurantRequest.owner_sub == g.sub).with_for_update())
        if existing and existing.status != 'REJECTED':
            return fail('이미 등록 요청이 있습니다.', 409)
        d = json.loads(request.form.get('payload', ''))
        if not isinstance(d, dict):
            raise ValueError('등록 정보를 확인하세요.')
        category = string(d, 'category', 40)
        if category not in ['한식', '일식', '양식', '중식', '카페']:
            raise ValueError('음식 종류를 선택하세요.')
        payload = dict(name=string(d, 'name', 100), region=string(d, 'region', 60), category=category,
                       address=string(d, 'address', 200), description=string(d, 'description', 500), menus=[])
        menus = d.get('menus')
        if not isinstance(menus, list) or not 1 <= len(menus) <= 10:
            raise ValueError('메뉴를 1~10개 입력하세요.')
        for i, m in enumerate(menus):
            if not isinstance(m, dict):
                raise ValueError('메뉴 형식을 확인하세요.')
            file = request.files.get(f'image_{i}')
            if not file:
                raise ValueError(f'메뉴 {i+1}의 음식 사진을 등록하세요.')
            content = normalize_image(file)
            payload['menus'].append(dict(name=string(m, 'name', 100), price=integer(m, 'price', 0, 10000000),
                                         description=string(m, 'description', 300, False), image=base64.b64encode(content).decode('ascii')))
        if existing:
            r = existing
            r.payload = payload
            r.status = 'PENDING'
            r.submission_key = uuid.uuid4().hex
            r.reason = ''
            r.reviewed_at = None
            r.reviewed_by = None
            r.created_at = datetime.now(KST).replace(tzinfo=None)
        else:
            r = RestaurantRequest(owner_sub=g.sub, submission_key=uuid.uuid4(
            ).hex, payload=payload, status='PENDING')
            g.db.add(r)
        g.db.commit()
        return jsonify(request_json(r)), 201
    except (ValueError, TypeError) as e:
        return fail(str(e) if not isinstance(e, json.JSONDecodeError) else '등록 정보 형식을 확인하세요.')
    except IntegrityError:
        g.db.rollback()
        return fail('이미 등록 요청이 있습니다. 새로고침하세요.', 409)


@app.get('/api/admin/registrations')
@authenticate('ADMIN')
def admin_registrations():
    status = request.args.get('status', 'PENDING')
    if status not in ('PENDING', 'APPROVED', 'REJECTED'):
        return fail('잘못된 상태입니다.')
    rows = g.db.scalars(select(RestaurantRequest).where(
        RestaurantRequest.status == status).order_by(RestaurantRequest.id.desc()).limit(100))
    return jsonify([request_json(r) for r in rows])


@app.get('/api/admin/registrations/<int:rid>')
@authenticate('ADMIN')
def admin_registration(rid):
    r = g.db.get(RestaurantRequest, rid)
    return jsonify(request_json(r, preview=True)) if r else fail('신청을 찾을 수 없습니다.', 404)


@app.post('/api/admin/registrations/<int:rid>/status')
@authenticate('ADMIN')
def review_registration(rid):
    try:
        d = body()
        target = d.get('status')
        if target not in ('APPROVED', 'REJECTED'):
            raise ValueError('승인 또는 반려를 선택하세요.')
        reason = string(d, 'reason', 500, target == 'REJECTED')
    except ValueError as e:
        return fail(str(e))
    # MySQL row lock serializes concurrent approvals. Deterministic S3 keys allow safe retry.
    r = g.db.scalar(select(RestaurantRequest).where(
        RestaurantRequest.id == rid).with_for_update())
    if not r:
        return fail('신청을 찾을 수 없습니다.', 404)
    if r.status != 'PENDING':
        return fail('이미 처리된 신청입니다.', 409)
    if d.get('submission_key') != r.submission_key:
        return fail('신청 내용이 변경되었습니다. 다시 확인하세요.', 409)
    payload = r.payload
    if target == 'APPROVED':
        if g.db.scalar(select(Restaurant.id).where(Restaurant.owner_sub == r.owner_sub).limit(1)):
            return fail('이미 등록된 식당이 있습니다.', 409)
        restaurant = Restaurant(owner_sub=r.owner_sub, **{k: payload[k] for k in (
            'name', 'region', 'category', 'address', 'description')})
        try:
            for i, m in enumerate(payload['menus']):
                key = f'approved/{r.submission_key}/{i}.jpg'
                image_store.put(key, base64.b64decode(
                    m['image'], validate=True))
                restaurant.menus.append(Menu(
                    name=m['name'], price=m['price'], description=m['description'], image_key=key))
        except Exception as exc:
            g.db.rollback()
            app.logger.error('Image storage failed: %s', type(exc).__name__)
            return fail('이미지 저장에 실패했습니다. 신청은 대기 상태입니다. 다시 시도하세요.', 503)
        g.db.add(restaurant)
        g.db.flush()
        r.restaurant_id = restaurant.id
    # Remove staged image bytes after approval/rejection. Public records exist only after approval.
    r.payload = {**payload, 'menus': [{k: m[k]
                                       for k in ('name', 'price', 'description')} for m in payload['menus']]}
    r.status = target
    r.reason = reason
    r.reviewed_by = g.sub
    r.reviewed_at = datetime.now(KST).replace(tzinfo=None)
    g.db.commit()
    return jsonify(request_json(r))


@app.get('/api/images/menu/<int:mid>')
def menu_image(mid):
    m = g.db.get(Menu, mid)
    if not m or not m.image_key:
        return fail('사진을 찾을 수 없습니다.', 404)
    try:
        content = image_store.get(m.image_key)
    except Exception as exc:
        app.logger.error('Image read failed: %s', type(exc).__name__)
        return fail('사진을 불러올 수 없습니다.', 503)
    return Response(content, mimetype='image/jpeg', headers={'X-Content-Type-Options': 'nosniff'})


@app.cli.command('init-db')
def init_db():
    if not DEMO:
        raise RuntimeError("Use managed DB initialization in AWS")
    Base.metadata.create_all(engine)
    print('Schema initialized')


@app.cli.command('seed-demo')
def seed_demo():
    if not DEMO:
        raise RuntimeError('Demo seed requires DEMO_MODE=true')
    with Session() as db:
        if db.scalar(select(func.count(Restaurant.id))):
            print('Already seeded')
            return
        rows = [('온기 한상', '종로', '한식', '정갈한 제철 식재료로 차린 따뜻한 한식 코스', '제철 한상', 29000), ('스시 하루', '강남', '일식', '셰프의 손길을 담은 신선한 스시와 사시미', '스시 오마카세', 65000), ('오후의 테이블', '성수', '양식', '여유로운 분위기에서 즐기는 파스타와 스테이크', '시그니처 파스타',
                                                                                                                                                       24000), ('화연 다이닝', '홍대', '중식', '향긋한 향신료와 깊은 풍미의 중식', '셰프 추천 코스', 32000), ('카페 모먼트', '성수', '카페', '향긋한 커피와 매일 구운 디저트', '브런치 세트', 18000), ('담소 그릴', '강남', '한식', '편안한 공간에서 즐기는 고기 요리', '그릴 한상', 39000)]
        for name, region, category, desc, menu, price in rows:
            r = Restaurant(owner_sub='demo-owner', name=name, region=region,
                           category=category, description=desc, address=f'서울 {region} (가상 식당)')
            r.menus = [Menu(name=menu, price=price, description='대표 메뉴 · 1인 가격'), Menu(
                name='프리미엄 코스', price=price+15000, description='추천 메뉴와 디저트 구성')]
            db.add(r)
        db.commit()
        print('Demo restaurants seeded')
