FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

COPY pyproject.toml README.md LICENSE ./
COPY geocoder_api ./geocoder_api

RUN pip install --no-cache-dir .

EXPOSE 8000

CMD ["uvicorn", "geocoder_api.main:app", "--host", "0.0.0.0", "--port", "8000"]
