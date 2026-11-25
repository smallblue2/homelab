.PHONY: ansible-playbook deploy-network deploy-media

ansible-playbook:
	ansible-playbook ~/homelab/ansible/site.yml -K

deploy-network:
	rsync -av ~/homelab/stacks/networking/ think:/opt/stacks/networking/

deploy-media:
	rsync -av ~/homelab/stacks/media/ think:/opt/stacks/media/

deploy-observability:
	rsync -av ~/homelab/stacks/observability/ think:/opt/stacks/observability/

deploy-homepage:
	rsync -av ~/homelab/stacks/homepage/ think:/opt/stacks/homepage/
