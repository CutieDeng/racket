# Autobahn|Testsuite (wstest) for the native architecture of the machine that builds it.
#
# The published image crossbario/autobahn-testsuite exists for amd64 only. This file follows its
# Dockerfile (github.com/crossbario/autobahn-testsuite, docker/Dockerfile, Apache 2.0): the same base
# and the same pinned Python 2 packages, with the testsuite installed from PyPI instead of a copied
# wheel. pypy:2-7-bullseye has amd64, arm64 and 386 images.
#
#   docker build -t net-http-autobahn .
FROM pypy:2-7-bullseye

RUN ln -s /usr/local/bin/pypy /usr/local/bin/python
RUN pip install 'pip==20.3.4' 'setuptools==44.0.0' 'wheel==0.36.2'
RUN pip install 'pycparser==2.21'
RUN pip install 'incremental==16.10.1'
RUN pip install 'pyOpenSSL==19.1.0'
RUN pip install 'cryptography==3.3.2'
RUN pip install --no-build-isolation 'Twisted==19.10.0'
RUN pip install --no-build-isolation 'autobahntestsuite==25.10.1'

VOLUME /config
VOLUME /reports
WORKDIR /
CMD ["wstest", "--help"]
