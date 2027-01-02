# A Git server over SSH for the pod tests. It lets one key in, and has one empty project. Nothing pushes this image.
FROM docker.io/library/alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
RUN apk add --no-cache git openssh-server && adduser -D -s /usr/bin/git-shell git && passwd -u git \
  && git init -q --bare -b main /home/git/project.git && chown -R git:git /home/git && install -d -m 700 -o git -g git /home/git/.ssh \
  && ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
COPY --chown=git:git --chmod=0600 key.pub /home/git/.ssh/authorized_keys
CMD ["/usr/sbin/sshd", "-D", "-e", "-o", "PasswordAuthentication=no", "-o", "HostKey=/etc/ssh/ssh_host_ed25519_key"]
