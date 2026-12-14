FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
# noVNC comes from this image, never from a runner: the agent controls what a runner serves.
ADD https://registry.npmjs.org/@novnc/novnc/-/novnc-1.3.0.tgz /tmp/novnc.tgz
RUN echo "75a14e4d9eaf7b03cfc800ca242303afebaf8d4d4694c8cc9f09dacf9dc49efb  /tmp/novnc.tgz" | sha256sum -c - \
  && mkdir novnc && tar xzf /tmp/novnc.tgz -C novnc --strip-components=1 --no-same-owner package/core package/vendor && rm /tmp/novnc.tgz && chmod -R a+rX novnc
COPY main.py fxa.html ./
USER nobody
CMD ["python", "main.py"]
