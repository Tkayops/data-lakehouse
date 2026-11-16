# Data science workbench: JupyterHub in one container, one Unix account and home directory per user,
# plus the libraries the training jobs use (requirements.txt).
ARG JUPYTERHUB_VERSION=5.4.6
FROM quay.io/jupyterhub/jupyterhub:${JUPYTERHUB_VERSION}
# No usage telemetry leaves the platform.
ENV PYTHONUNBUFFERED=1 MLFLOW_DISABLE_TELEMETRY=true DO_NOT_TRACK=true GIT_PYTHON_REFRESH=quiet PIP_BREAK_SYSTEM_PACKAGES=1
COPY requirements.txt /tmp/requirements.txt
RUN python3 -m pip install --no-cache-dir -r /tmp/requirements.txt \
 && python3 -c "import jupyterhub, oauthenticator, sklearn, pandas, mlflow; print('jupyterhub', jupyterhub.__version__, 'sklearn', sklearn.__version__, 'pandas', pandas.__version__, 'mlflow', mlflow.__version__)"
WORKDIR /srv/jupyterhub
EXPOSE 8000
