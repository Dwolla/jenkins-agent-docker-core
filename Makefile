JENKINS_REMOTING_TAG := 3396.ve02b_5cde31b_2-4-jdk21
IMAGE := dwolla/jenkins-agent-core:${JENKINS_REMOTING_TAG}-SNAPSHOT

# One core image: the agent runs on the inbound-agent's Java 21. Images that need a different
# build JDK (the sbt images) add it themselves and point JAVA_HOME at it.
all: build
.PHONY: all build clean test e2e

build: Dockerfile
	docker build \
	  --build-arg JENKINS_REMOTING_TAG=${JENKINS_REMOTING_TAG} \
	  --tag ${IMAGE} \
	  .

test:
	shellcheck -x build/sdkman-init-wrapper.sh test/*.sh test/lib/*.sh
	test/sdkman-init-wrapper-test.sh

# Tests the wrapper against the real SDKMAN in the image: needs Docker, and no network once built
e2e: build
	test/sdkman-init-wrapper-e2e.sh ${IMAGE}

clean:
	docker rmi -f ${IMAGE}
