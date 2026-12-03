# ms2 — FastAPI voice AI service (Whisper + LangGraph)

FROM python:3.13-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \q12 
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HF_HOME=/models

WORKDIR /app

# Dependencies first so code changes don't invalidate the pip layer
COPY requirements.txt .
RUN pip install -r requirements.txt

COPY . .

# Non-root user; writable dirs for temp audio and the Whisper model cache
RUN useradd --create-home --uid 10001 appuser \
    && mkdir -p /app/temp /models \
    && chown -R appuser:appuser /app/temp /models
USER appuser

EXPOSE 8000

# First boot downloads the Whisper model, so allow a long start period.
# The app only serves requests after its lifespan (model load) finishes.
HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=3 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/api/v1/health', timeout=4).status == 200 else 1)"

# Exactly ONE worker: conversation state lives in process memory (session_store.py).
# Multiple workers would split a conversation across processes and break it.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1"]
