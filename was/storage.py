"""Validated images and private S3 storage. Local storage is demo-only."""
import io
import os
from pathlib import Path
from PIL import Image, ImageOps, UnidentifiedImageError

Image.MAX_IMAGE_PIXELS = 16_000_000
MAX_UPLOAD = 2 * 1024 * 1024
MAX_JPEG = 700 * 1024


def normalize_image(file):
    raw = file.read(MAX_UPLOAD + 1)
    if not raw or len(raw) > MAX_UPLOAD:
        raise ValueError('사진은 파일당 최대 2MB입니다.')
    try:
        with Image.open(io.BytesIO(raw)) as img:
            if img.format not in ('JPEG', 'PNG', 'WEBP') or img.width * img.height > Image.MAX_IMAGE_PIXELS:
                raise ValueError('JPG, PNG, WEBP 사진만 허용합니다 (최대 1600만 픽셀).')
            img = ImageOps.exif_transpose(img)
            img.thumbnail((1200, 1200))
            if img.mode in ('RGBA', 'LA') or 'transparency' in img.info:
                rgba = img.convert('RGBA')
                bg = Image.new('RGB', rgba.size, 'white')
                bg.paste(rgba, mask=rgba.getchannel('A'))
                img = bg
            else:
                img = img.convert('RGB')
            for quality in (85, 70, 55):
                output = io.BytesIO()
                img.save(output, 'JPEG', quality=quality, optimize=True)
                if output.tell() <= MAX_JPEG:
                    return output.getvalue()
            raise ValueError('사진 용량을 줄여 다시 등록하세요.')
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError, SyntaxError) as exc:
        raise ValueError('유효한 음식 사진을 선택하세요.') from exc


class ImageStore:
    def __init__(self, demo):
        self.demo = demo
        self.bucket = os.getenv('S3_IMAGE_BUCKET', '')
        self.root = Path(os.getenv('LOCAL_IMAGE_DIR', '/app/media'))
        self.region = os.getenv('AWS_REGION', 'ap-northeast-2')
        if not demo and not self.bucket:
            raise RuntimeError('S3_IMAGE_BUCKET is required outside demo mode')

    def client(self):
        import boto3
        from botocore.config import Config
        return boto3.client('s3', region_name=self.region,
                            config=Config(connect_timeout=5, read_timeout=10, retries={'total_max_attempts': 2}))

    def put(self, key, content):
        if self.demo:
            path = self.root / key
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        else:
            self.client().put_object(Bucket=self.bucket, Key=key, Body=content,
                                     ContentType='image/jpeg', ServerSideEncryption='AES256')

    def get(self, key):
        if self.demo:
            return (self.root / key).read_bytes()
        result = self.client().get_object(Bucket=self.bucket, Key=key)
        with result['Body'] as stream:
            data = stream.read(MAX_JPEG + 1)
        if len(data) > MAX_JPEG:
            raise ValueError('Unexpected image size')
        return data
