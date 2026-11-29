# env (coreutils-env's /usr/bin/env, a binary of its own, not /bin/coreutils):
# as shebangs run it, #!/usr/bin/env and #!/usr/bin/env -S, before every
# script of node, python3 and the rest; and its own options and listing.
W=/tmp/aojit/env/work; rm -rf $W; mkdir -p $W; cd $W
printf '#!/usr/bin/env sh\necho "$0 $1"\n' > plain.sh
printf '#!/usr/bin/env -S sh -e\necho "$1"\n' > split.sh
printf '#!/usr/bin/env -S A=1 B=two sh\necho "$A $B $1"\n' > assign.sh
chmod +x plain.sh split.sh assign.sh
i=0
while [ $i -lt 50 ]; do
    ./plain.sh $i; ./split.sh $i; ./assign.sh $i
    i=$((i + 1))
done | sort | uniq | wc -l
printf '#!/usr/bin/env python3\nprint(6 * 7)\n' > py.py; chmod +x py.py; ./py.py
env | sort | wc -l
env -i A=1 B=2 /usr/bin/env | sort
env -i PATH=/usr/bin:/bin sh -c 'echo $PATH'
env -u HOME sh -c 'echo "${HOME-unset}"'
env --chdir=/ pwd
env -0 | tr '\0' '\n' | wc -l
env A=1 B=2 C=3 sh -c 'echo $A$B$C'
env -S 'A=1 sh -c "echo \$A"'
env --version | head -1
cd /; rm -rf $W
