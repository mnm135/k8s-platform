# boto3 comes with the base image, so the digest pins it too.
FROM public.ecr.aws/lambda/python:3.14@sha256:ac9733382b5be786342d4b61733b9ffac44c1d8868158137052ac542b20437f7 AS base
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

FROM base AS test
COPY requirements-dev.txt ./
RUN pip install --no-cache-dir -r requirements-dev.txt
COPY *.py ./
RUN ruff check --no-cache . && ruff format --no-cache --check . && python -m pytest -q -p no:cacheprovider

FROM base
COPY app.py ./
CMD ["app.handler"]
