.PHONY: ansible-playbook deploy-network deploy-media deploy-observability deploy-homepage deploy-vaultwarden

ansible-playbook:
	cd ansible && ansible-playbook site.yml -K

deploy-network:
	rsync -av ./stacks/networking/ think:/opt/stacks/networking/

deploy-media:
	rsync -av ./stacks/media/ think:/opt/stacks/media/

deploy-observability:
	rsync -av ./stacks/observability/ think:/opt/stacks/observability/

deploy-homepage:
	rsync -av ./stacks/homepage/ think:/opt/stacks/homepage/

deploy-vaultwarden:
	rsync -av ./stacks/vaultwarden/ think:/opt/stacks/vaultwarden/
